import XCTest

/// W44.reocr-reader: Flag as Poor OCR (⌃⌘P) writes the `OCR Poor` tag and its shared flag record, Show Poor OCR Only
/// lists the flagged file alone, Improve OCR… hands it to Archive Processor, and a second ⌃⌘P removes the flag.
/// Scratch fixture only. The shared folder is the fixture script's `AR-GUI-ImproveOCR`, beside (never inside) the
/// archive, connected by path; no Processor is installed in the VM, so the DEBUG hand-off recorder stands in for
/// Launch Services and the status line says what was sent.
final class ImproveOCRUITests: FixtureUITestCase {
    private var supportDir: URL!

    override var extraLaunchArguments: [String] {
        ["-ARUITestImproveOCRSupport", supportDir.path, "-ARUITestImproveOCRHandoff"]
    }

    private let fileName = "00004 IMG — Brown.pdf"
    private var savedBaseline: FixtureFileTagBaseline?

    private struct FlagKeyRecord: Decodable {
        let rootGUID: UUID
        let relativePath: String
    }

    private struct FlagEventRecord: Decodable {
        let sequence: Int
        let operationID: UUID
        let generation: UUID
        let flagged: Bool
        let requested: Bool?
        let origin: String
        let app: String
        let date: Date
    }

    override func setUp() async throws {
        // Per-test private (0700) scratch folder inside the runner's writable temporary directory so
        // both the sandboxed runner (for cleanup) and Debug Reader (via /Users/ exception) have full
        // access, avoiding the read-only shared AR-GUI-ImproveOCR entitlement (S-766).
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AR-GUI-ImproveOCR-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        supportDir = dir
        try await super.setUp()
    }

    override func tearDown() async throws {
        // Terminate Reader before restoring baseline xattrs and deleting the per-test support dir (S-766).
        app?.terminate()
        app = nil
        var cleanupError: Error?
        if let baseline = savedBaseline {
            do { try baseline.restore() } catch { cleanupError = cleanupError ?? error }
        }
        savedBaseline = nil
        if let dir = supportDir {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already removed.
            } catch {
                cleanupError = cleanupError ?? error
            }
        }
        supportDir = nil
        try await super.tearDown()
        if let cleanupError { throw cleanupError }
    }

    func testFlagFilterHandOffAndUnflag() throws {
        try requireGeneratedScratchFixtureForTagWrites()

        typeInField("ar.filter.name", text: "00004")
        XCTAssertTrue(waitForRowCount(1), "the name filter should isolate the scratch document")
        clickRow(0)
        if isFlagged() {   // normalize if left by an earlier run before capturing clean baseline
            pressKey("p", modifiers: [.command, .control])
            XCTAssertTrue(waitForFlag(false))
        }
        let baseline = try FixtureFileTagBaseline.capture(path: filePath)
        savedBaseline = baseline
        let baselineEvents = decodedFlagEvents()

        pressKey("p", modifiers: [.command, .control])
        XCTAssertTrue(waitForFlag(true), "⌃⌘P should write OCR Poor to the file")
        XCTAssertTrue(waitForStatus(containing: "Flagged 1 file as poor OCR"), "the status line should say so")
        let flagEvent = try XCTUnwrap(
            waitForDecodedEvent(afterSequence: baselineEvents.last?.sequence ?? 0),
            "flagging must emit a decodable ImproveOCR flag event for \(fileName)"
        )
        XCTAssertEqual(flagEvent.origin, "flag")
        XCTAssertTrue(flagEvent.flagged)
        XCTAssertEqual(flagEvent.app, "Archive Reader")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: filePath)), baseline.bytes,
                       "flagging must never modify PDF bytes")
        _ = captureScreenshot("w44-reader-flagged")

        // The filter: every file but the flagged one leaves the list.
        let nameField = app.textFields["ar.filter.name"]
        nameField.click()
        nameField.typeKey("a", modifierFlags: .command)
        nameField.typeKey(.delete, modifierFlags: [])
        waitForRows(minimum: 2, timeout: 10)
        clickMenuItem("Sort & Filter", "Show Poor OCR Only")
        app.openReaderFilters()
        let chip = app.descendants(matching: .any)["ar.filter.poorOCR"]
        XCTAssertTrue(chip.waitForExistence(timeout: 5), "the poor-OCR filter should show its chip")
        XCTAssertTrue(waitForRowCount(1), "only the flagged file should be listed")
        _ = captureScreenshot("w44-reader-poor-ocr-filter")

        // The hand-off.
        app.buttons["ar.filter.more"].click()
        clickRow(0)
        app.readerSubmenuItem("Selection", "OCR", "Improve OCR…").click()
        XCTAssertTrue(waitForStatus(containing: "Opening Archive Processor to improve the OCR of 1 file"),
                      "Improve OCR… should hand the file to the Processor")

        // Unflag: the title follows the selection, and the file leaves the filtered list once its write verified.
        let removeFlag = app.readerSubmenuItem("Selection", "OCR", "Remove Poor OCR Flag")
        XCTAssertTrue(removeFlag.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        pressKey("p", modifiers: [.command, .control])
        XCTAssertTrue(waitForFlag(false), "a second ⌃⌘P should remove the flag")
        XCTAssertTrue(waitForRowCount(0), "the unflagged file should leave the poor-OCR list")
        let unflagEvent = try XCTUnwrap(
            waitForDecodedEvent(afterSequence: flagEvent.sequence),
            "unflagging must emit a subsequent decodable ImproveOCR unflag event for \(fileName)"
        )
        XCTAssertGreaterThan(unflagEvent.sequence, flagEvent.sequence)
        XCTAssertNotEqual(unflagEvent.generation, flagEvent.generation)
        XCTAssertEqual(unflagEvent.origin, "unflag")
        XCTAssertFalse(unflagEvent.flagged)
        XCTAssertEqual(unflagEvent.app, "Archive Reader")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: filePath)), baseline.bytes,
                       "unflagging must never modify PDF bytes")
        let currentRaw = Set(FixtureFileTagBaseline.rawTagEntries(atPath: filePath))
        for entry in baseline.rawEntries where FixtureFileTagBaseline.tagName(of: entry).caseInsensitiveCompare("OCR Poor") != .orderedSame {
            XCTAssertTrue(currentRaw.contains(entry), "baseline tag entry '\(entry)' must survive flag/unflag")
        }
        XCTAssertEqual(FixtureFileTagBaseline.labelNumber(atPath: filePath), baseline.labelNumber)
    }

    // MARK: Helpers

    private var filePath: String { URL(fileURLWithPath: Self.fixturePath).appendingPathComponent(fileName).path }

    private func isFlagged() -> Bool {
        let names = ((try? URL(fileURLWithPath: filePath).resourceValues(forKeys: [.tagNamesKey]))?.tagNames) ?? []
        return names.contains { $0.caseInsensitiveCompare("OCR Poor") == .orderedSame }
    }

    private func waitForFlag(_ flagged: Bool, timeout: TimeInterval = 10) -> Bool {
        wait(timeout) { self.isFlagged() == flagged }
    }

    /// Decode every finished event under `Flags/<digest>/events/` whose `key.json` matches this fixture
    /// root GUID and `fileName`, sorted by sequence.
    private func decodedFlagEvents() -> [FlagEventRecord] {
        let flagsDir = supportDir.appendingPathComponent("Flags", isDirectory: true)
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: flagsDir, includingPropertiesForKeys: nil) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let expectedGUID = UUID(uuidString: "a4f1c2d8-0e3b-4a71-9c55-6d8e1f2a3b40")!
        for dir in dirs {
            let keyURL = dir.appendingPathComponent("key.json")
            guard let keyData = try? Data(contentsOf: keyURL),
                  let key = try? decoder.decode(FlagKeyRecord.self, from: keyData),
                  key.rootGUID == expectedGUID, key.relativePath == fileName else {
                continue
            }
            let eventsDir = dir.appendingPathComponent("events", isDirectory: true)
            guard let files = try? FileManager.default.contentsOfDirectory(at: eventsDir, includingPropertiesForKeys: nil) else {
                return []
            }
            return files
                .filter { $0.pathExtension == "json" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
                .compactMap { url in
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return try? decoder.decode(FlagEventRecord.self, from: data)
                }
                .sorted { $0.sequence < $1.sequence }
        }
        return []
    }

    private func waitForDecodedEvent(afterSequence prior: Int, timeout: TimeInterval = 10) -> FlagEventRecord? {
        var found: FlagEventRecord?
        _ = wait(timeout) {
            if let latest = self.decodedFlagEvents().last, latest.sequence > prior {
                found = latest
                return true
            }
            return false
        }
        return found
    }

    private func waitForStatus(containing text: String, timeout: TimeInterval = 10) -> Bool {
        let status = app.staticTexts["ar.status.message"]
        return wait(timeout) { status.exists && status.accessibilityText.contains(text) }
    }

    private func clickMenuItem(_ menu: String, _ item: String) {
        app.activate()
        app.menuBars.element(boundBy: 0).menuBarItems[menu].click()
        let entry = app.menuItems[item]
        XCTAssertTrue(entry.waitForExistence(timeout: 5), "\(menu) should offer \(item)")
        entry.click()
    }

    private func waitForRowCount(_ expected: Int, timeout: TimeInterval = 10) -> Bool {
        wait(timeout) { self.rowCount == expected }
    }

    private func wait(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
        return condition()
    }
}
