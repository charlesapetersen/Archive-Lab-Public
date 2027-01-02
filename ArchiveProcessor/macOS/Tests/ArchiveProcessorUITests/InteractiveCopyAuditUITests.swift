import AppKit
import XCTest

/// Exercise the same sheet from first launch, the Process Files sidebar and Settings.
/// All captures and preferences belong to this guest's scratch run.
@MainActor
final class InteractiveCopyAuditUITests: XCTestCase {
    private var app: XCUIApplication!
    private var scratchRoot: URL!
    private var inputDirectory: URL!
    private var outputDirectory: URL!

    override func setUp() async throws {
        continueAfterFailure = false
        scratchRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-processor-copy-audit-\(UUID().uuidString)", isDirectory: true)
        inputDirectory = scratchRoot.appendingPathComponent("IN", isDirectory: true)
        outputDirectory = scratchRoot.appendingPathComponent("OUT", isDirectory: true)
        try FileManager.default.createDirectory(at: inputDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        app = .archiveProcessorUITestApp()
    }

    override func tearDown() async throws {
        app?.terminate()
        app = nil
    }

    func testFirstTimeUserInteractiveCopyAndStateTransitions() throws {
        relaunch(extra: [
            "-APUITestGeneralInterview",
            "-APUITestManagedOCR",
            "-APUITestFreshReader",
            "-ArchiveUITestAppearance", "light"
        ])

        let wizard = element("ap.advisor")
        XCTAssertTrue(wizard.waitForExistence(timeout: 12))
        let sheet = app.sheets.firstMatch
        func click(_ id: String) {
            let control = element(id)
            XCTAssertTrue(control.waitForExistence(timeout: 8), id)
            scrollUntilHittable(control, in: sheet)
            XCTAssertTrue(control.isEnabled && control.isHittable, id)
            control.click()
        }
        func edit(_ id: String, _ value: String) {
            click(id)
            app.typeKey("a", modifierFlags: .command)
            app.typeText(value)
        }
        func step(_ marker: String, _ name: String) {
            XCTAssertTrue(element(marker).waitForExistence(timeout: 10), marker)
            XCTAssertTrue(element("ap.advisor.back").isEnabled)
            LayoutGuard.waitUntilSettled(sheet)
            attachScreenshot(name)
        }

        step("ap.advisor.outputStep", "audit-00-output-destination")
        XCTAssertFalse(element("ap.advisor.liveRecommendation").exists, "F4-F5: live estimate bar hidden on output step")
        click("ap.advisor.next")
        step("ap.advisor.verticalText", "audit-01-dates-languages-scripts")
        XCTAssertFalse(element("ap.advisor.diplomaticSpelling").exists, "F3: original spelling is unconditional default")
        XCTAssertFalse(element("ap.advisor.similarMaterial").exists, "F2: no unprompted similar-material dropdown on p1")
        XCTAssertFalse(element("ap.advisor.liveRecommendation").exists, "F4-F5: live estimate bar hidden on p1")
        click("ap.advisor.verticalText")
        click("ap.advisor.language")
        let language = element("ap.advisor.language.search")
        XCTAssertTrue(language.waitForExistence(timeout: 5))
        language.typeText("Ottoman")
        let ottoman = element("ap.advisor.language.ota")
        XCTAssertTrue(ottoman.waitForExistence(timeout: 5))
        ottoman.click()
        attachScreenshot("audit-02-language")
        element("ap.advisor.language.done").click()
        XCTAssertTrue(language.waitForNonExistence(timeout: 5))

        click("ap.advisor.script")
        let script = element("ap.advisor.script.search")
        XCTAssertTrue(script.waitForExistence(timeout: 5))
        let typical = element("ap.advisor.script.persianOttomanUrdu")
        XCTAssertTrue(typical.waitForExistence(timeout: 5) && typical.isHittable,
                      "Ottoman Turkish must suggest a typical script without searching")
        XCTAssertTrue(element("ap.advisor.script.others").exists)
        XCTAssertFalse(element("ap.advisor.script.japanese").exists)
        typical.click()
        attachScreenshot("audit-03-typical-scripts")
        script.click()
        script.typeText("Other historical")
        let other = element("ap.advisor.script.otherHistorical")
        XCTAssertTrue(other.waitForExistence(timeout: 5) && other.isEnabled)
        other.click()
        attachScreenshot("audit-04-other-scripts")
        element("ap.advisor.script.done").click()
        XCTAssertTrue(script.waitForNonExistence(timeout: 5))

        click("ap.advisor.next")
        step("ap.advisor.measure", "audit-01-materials")
        click("ap.advisor.kind.handwritten")
        click("ap.advisor.kind.printed")
        edit("ap.advisor.pages", "120")
        click("ap.advisor.next")
        step("ap.advisor.weeklyPlanLimit", "audit-05-limits")
        XCTAssertFalse(element("ap.advisor.budget").exists, "F7: API Most to spend removed from wizard")
        XCTAssertTrue(element("ap.advisor.liveRecommendation").exists, "F5: live bar visible on limits page")
        edit("ap.advisor.weeklyPlanLimit", "50")
        click("ap.advisor.subscriptionTier.medium")
        let timeSlider = app.sliders["ap.advisor.hoursSlider"]
        XCTAssertTrue(timeSlider.exists)
        scrollUntilHittable(timeSlider, in: sheet)
        // Click the right end of the track rather than `adjust(toNormalizedSliderPosition: 1)`:
        // on macOS 27's 71-step slider, XCUITest's normalized adjustment stops at 70 instead of 72.
        timeSlider.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.5)).click()
        XCTAssertTrue(waitUntil { self.renderedText(of: self.element("ap.advisor.hours")).contains("72") },
                      "expected 72, got \(renderedText(of: element("ap.advisor.hours")))")
        edit("ap.advisor.hours", "6")
        click("ap.advisor.next")
        step("ap.advisor.summary", "audit-06-recommended")
        XCTAssertFalse(element("ap.quickStart.choice.cloudAPI").exists, "F7: API keys removed from wizard")
        let choices = ["fastFree", "higherAccuracyMac", "subscription"]
            .map { element("ap.quickStart.choice." + $0) }
        XCTAssertTrue(choices.allSatisfy { $0.exists && $0.isEnabled && $0.isHittable },
                      "F9: all 3 reader modes including AI subscriptions must be visible without scrolling")
        XCTAssertTrue(choices.contains { $0.label.localizedCaseInsensitiveContains("Recommended") },
                      "The recommended mode must have an accessible label")

        click("ap.quickStart.choice.higherAccuracyMac")
        click("ap.advisor.next")
        let slider = element("ap.models.budget")
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        scrollUntilHittable(slider, in: sheet)
        let download = element("ap.models.download")
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).click()
        XCTAssertTrue(waitUntil { download.exists && !download.isEnabled })
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).click()
        XCTAssertTrue(waitUntil { download.isEnabled })
        XCTAssertTrue(element("ap.models.breaks").exists)
        XCTAssertTrue(element("ap.models.folder").exists)
        attachScreenshot("audit-07-local-models")

        click("ap.advisor.back")
        click("ap.quickStart.choice.subscription")
        click("ap.advisor.next")
        click("ap.quickStart.subscription")
        XCTAssertTrue(app.menuItems["Antigravity CLI"].exists)
        app.menuItems["ChatGPT (Codex CLI)"].click()
        attachScreenshot("audit-09-subscription")

        app.openAdvancedAdvisor()
        XCTAssertTrue(element("ap.advisor.inputs").waitForExistence(timeout: 8))
        XCTAssertTrue(element("ap.advisor.override.reading").exists)
        attachScreenshot("audit-10-advanced")
        sheet.radioButtons["Range"].click()
        XCTAssertTrue(element("ap.sheet.range.reading.chart").waitForExistence(timeout: 8))
        attachScreenshot("audit-11-range")
        click("ap.advisor.basic")
        step("ap.quickStart.subscription", "audit-12-back-from-advanced")
        click("ap.advisor.next")
        step("ap.features.save", "audit-13-features")
        for id in ["dating", "grouping", "naming"] {
            XCTAssertEqual(checkboxValue(element("ap.features." + id)), 1, id)
        }
        click("ap.features.dating")
        attachScreenshot("audit-14-chosen-features")

        // Walk back through the questions before retracing them and finishing.
        click("ap.advisor.back")
        step("ap.quickStart.subscription", "audit-15-back-to-setup")
        XCTAssertTrue(renderedText(of: element("ap.quickStart.subscription")).contains("Codex"))
        click("ap.advisor.back")
        step("ap.advisor.summary", "audit-15-back-to-recommendation")
        click("ap.advisor.back")
        step("ap.advisor.weeklyPlanLimit", "audit-16-back-to-limits")
        XCTAssertTrue(renderedText(of: element("ap.advisor.weeklyPlanLimit")).contains("50"))
        XCTAssertTrue(renderedText(of: element("ap.advisor.hours")).contains("6"))
        click("ap.advisor.back")
        step("ap.advisor.measure", "audit-17-back-to-materials")
        XCTAssertTrue(renderedText(of: element("ap.advisor.pages")).contains("120"))
        click("ap.advisor.back")
        step("ap.advisor.verticalText", "audit-17-back-to-writing")
        XCTAssertEqual(checkboxValue(element("ap.advisor.verticalText")), 1)
        app.showSetupRecommendations()
        click("ap.advisor.next")
        click("ap.advisor.next")
        step("ap.features.save", "audit-18-return-to-features")
        XCTAssertEqual(checkboxValue(element("ap.features.dating")), 0)
        for id in ["grouping", "naming"] {
            XCTAssertEqual(checkboxValue(element("ap.features." + id)), 1, id)
        }
        click("ap.features.save")
        XCTAssertTrue(wizard.waitForNonExistence(timeout: 8))
        XCTAssertTrue(renderedText(of: element("ap.ocr.readerSummary")).contains("Codex"))

        let sidebar = element("ap.ocr.advisor")
        XCTAssertTrue(sidebar.waitForExistence(timeout: 8))
        XCTAssertFalse(element("ap.ocr.preset").exists)
        attachScreenshot("audit-19-sidebar")
        sidebar.click()
        step("ap.advisor.outputStep", "audit-20-from-sidebar")
        click("ap.advisor.back")
        XCTAssertTrue(wizard.waitForNonExistence(timeout: 5))

        app.showSettingsWindow()
        XCTAssertTrue(app.showSettingsPanel("General"))
        let setup = element("ap.settings.setupQuestions")
        XCTAssertTrue(setup.waitForExistence(timeout: 8))
        XCTAssertFalse(element("ap.settings.featureChoices").exists)
        XCTAssertFalse(element("ap.settings.advisorCard").exists)
        attachScreenshot("audit-21-settings")
        setup.click()
        step("ap.advisor.outputStep", "audit-22-from-settings")
        app.showSetupRecommendations()
        click("ap.quickStart.choice.subscription")
        click("ap.advisor.next")
        click("ap.advisor.next")
        step("ap.features.skip", "audit-23-skip-features")
        click("ap.features.grouping")
        XCTAssertEqual(checkboxValue(element("ap.features.grouping")), 0)
        click("ap.features.skip")
        XCTAssertTrue(wizard.waitForNonExistence(timeout: 8))
        XCTAssertTrue(renderedText(of: element("ap.ocr.taggingMode")).contains("Automatic"))
    }

    /// W50.beta2-proc-r8-audit-wizard-precision: verify F8 Limits footnote above fold, F9 all 3 reader modes
    /// including AI subscriptions above fold even with mixed material (3-5 plans) + language guidance,
    /// and F12 inline Cancel button (`ap.models.cancel`) inside Setup Wizard Step 5 (`Model setup`).
    func testRound8WizardFoldVisibilityAndInlineCancel() throws {
        relaunch(extra: [
            "-APUITestGeneralInterview",
            "-APUITestManagedOCR",
            "-APUITestManagedDownloadDiskSpace",
            "-APUITestFreshReader",
            "-ArchiveUITestAppearance", "light"
        ])

        let wizard = element("ap.advisor")
        XCTAssertTrue(wizard.waitForExistence(timeout: 12))
        let sheet = app.sheets.firstMatch
        func click(_ id: String) {
            let control = element(id)
            XCTAssertTrue(control.waitForExistence(timeout: 8), id)
            scrollUntilHittable(control, in: sheet)
            XCTAssertTrue(control.isEnabled && control.isHittable, id)
            control.click()
        }
        func edit(_ id: String, _ value: String) {
            click(id)
            app.typeKey("a", modifierFlags: .command)
            app.typeText(value)
        }

        // Step 1: Output -> Next
        XCTAssertTrue(element("ap.advisor.outputStep").waitForExistence(timeout: 8))
        click("ap.advisor.next")

        // Step 2: Writing -> pick Norwegian so Step 4 shows language guidance
        XCTAssertTrue(element("ap.advisor.language").waitForExistence(timeout: 8))
        click("ap.advisor.language")
        let language = element("ap.advisor.language.search")
        XCTAssertTrue(language.waitForExistence(timeout: 5))
        language.typeText("Norwegian")
        let norwegian = element("ap.advisor.language.no")
        XCTAssertTrue(norwegian.waitForExistence(timeout: 5))
        norwegian.click()
        element("ap.advisor.language.done").click()
        XCTAssertTrue(language.waitForNonExistence(timeout: 5))
        click("ap.advisor.next")

        // Step 3: Material -> select mixed kinds (Typewritten, Printed, Handwritten) so Step 4 emits 3-5 reading plans
        XCTAssertTrue(element("ap.advisor.measure").waitForExistence(timeout: 8))
        click("ap.advisor.kind.typewritten")
        click("ap.advisor.kind.printed")
        click("ap.advisor.kind.handwritten")
        edit("ap.advisor.pages", "200")
        click("ap.advisor.next")

        // Step 4 (Limits): verify bottom processEstimate.note fits cleanly above the fold without scrolling (F8)
        XCTAssertTrue(element("ap.advisor.weeklyPlanLimit").waitForExistence(timeout: 8))
        click("ap.advisor.subscriptionTier.medium")
        LayoutGuard.waitUntilSettled(sheet)
        attachScreenshot("r8-audit-limits-fold")
        let limitsNote = element("ap.advisor.timeEstimateNote")
        XCTAssertTrue(limitsNote.exists, "F8: Limits footnote must exist")
        let liveBar = element("ap.advisor.liveRecommendation")
        XCTAssertTrue(liveBar.exists, "F8: live bar must exist on Limits step")
        XCTAssertTrue(limitsNote.frame.maxY <= liveBar.frame.minY + 2,
                      "F8: Limits footnote (maxY=\(limitsNote.frame.maxY)) must sit above the footer fold (liveBar.minY=\(liveBar.frame.minY)) without scrolling")

        click("ap.advisor.next")

        // Step 5 (Recommended Setup): verify language guidance + mixed plans + all 3 reader modes above fold (F9)
        XCTAssertTrue(element("ap.advisor.summary").waitForExistence(timeout: 8))
        LayoutGuard.waitUntilSettled(sheet)
        attachScreenshot("r8-audit-recommended-fold")
        XCTAssertTrue(element("ap.advisor.reviewLanguageGuidance").exists,
                      "F9 test precondition: language guidance should be shown on Step 4")
        let planButtons = element("ap.advisor.readingFrontier").buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH 'ap.advisor.readingPlan.'"))
        XCTAssertGreaterThanOrEqual(planButtons.count, 3,
                                    "F9 test precondition: expected 3-5 reading plans for mixed material, got \(planButtons.count)")
        let reviewLiveBar = element("ap.advisor.liveRecommendation")
        for mode in ["fastFree", "higherAccuracyMac", "subscription"] {
            let choice = element("ap.quickStart.choice." + mode)
            XCTAssertTrue(choice.exists && choice.isEnabled && choice.isHittable,
                          "F9: reader mode \(mode) must be visible and hittable without scrolling")
            XCTAssertTrue(choice.frame.maxY <= reviewLiveBar.frame.minY + 2,
                          "F9: reader mode \(mode) (maxY=\(choice.frame.maxY)) must fit above fold (liveBar.minY=\(reviewLiveBar.frame.minY))")
        }

        // Step 6 (Model setup): verify F12 inline Cancel button (`ap.models.cancel`) cancels an active download
        click("ap.quickStart.choice.higherAccuracyMac")
        click("ap.advisor.next")
        let downloadButton = element("ap.models.download")
        XCTAssertTrue(downloadButton.waitForExistence(timeout: 8))
        scrollUntilHittable(downloadButton, in: sheet)
        XCTAssertTrue(downloadButton.isEnabled, "F12: Download button must be enabled with managed disk space")
        downloadButton.click()

        let confirmDownload = sheet.buttons["Download"].firstMatch
        XCTAssertTrue(confirmDownload.waitForExistence(timeout: 6), "F12: download confirmation dialog must appear")
        confirmDownload.click()

        let cancelButton = element("ap.models.cancel")
        XCTAssertTrue(cancelButton.waitForExistence(timeout: 8), "F12: inline Cancel button must appear while downloading")
        scrollUntilHittable(cancelButton, in: sheet)
        XCTAssertTrue(cancelButton.isEnabled && cancelButton.isHittable)
        attachScreenshot("r8-audit-model-downloading")
        cancelButton.click()

        XCTAssertTrue(cancelButton.waitForNonExistence(timeout: 8), "F12: clicking Cancel must stop the download")
        XCTAssertTrue(downloadButton.waitForExistence(timeout: 8), "F12: Download button must return after Cancel")
        attachScreenshot("r8-audit-model-cancelled")
    }

    // MARK: - Helpers

    private func relaunch(extra: [String]) {
        app.terminate()
        app.launchArguments = UITestLaunch.arguments([
            "-APUITestMode",
            "-APUITestOutputDirectory", outputDirectory.path
        ] + extra)
        app.launchEnvironment = [
            "ARCHIVEPROC_HEADLESS": "1",
            "ARCHIVEPROC_TEST_STATE_ROOT": scratchRoot.appendingPathComponent("state").path
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10),
                      "main window must appear on launch")
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func renderedText(of element: XCUIElement) -> String {
        guard element.exists else { return "" }
        if let value = element.value as? String, !value.isEmpty { return value }
        return element.label
    }

    private func checkboxValue(_ element: XCUIElement) -> Int? {
        (element.value as? NSNumber)?.intValue ?? Int(element.value as? String ?? "")
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }

    private func scrollUntilHittable(_ target: XCUIElement, in container: XCUIElement) {
        let scrollView = container.scrollViews.firstMatch
        guard scrollView.exists else { return }
        let id = target.identifier
        // Accessibility can report a scrolled control as hittable even when the fixed footer covers its center;
        // only scroll controls that live inside the scroll view (leaving fixed header/footer buttons untouched).
        if !id.isEmpty {
            guard scrollView.descendants(matching: .any)[id].exists else { return }
            for _ in 0..<16 {
                let scrollFrame = scrollView.frame
                let targetFrame = target.frame
                if target.isHittable && scrollFrame.contains(targetFrame) { return }
                scrollView.scroll(byDeltaX: 0, deltaY: targetFrame.minY < scrollFrame.minY ? 140 : -140)
            }
            return
        }
        for _ in 0..<16 {
            if target.isHittable { return }
            scrollView.scroll(byDeltaX: 0, deltaY: -120)
        }
        for _ in 0..<16 {
            if target.isHittable { return }
            scrollView.scroll(byDeltaX: 0, deltaY: 160)
        }
    }

    private func attachScreenshot(_ name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let path = scratchRoot.appendingPathComponent("\(name).png")
        do {
            try screenshot.pngRepresentation.write(to: path, options: .atomic)
            print("[shot] \(name): wrote \(path.path)")
        } catch {
            XCTFail("could not write UI-test screenshot: \(error)")
        }
    }
}
