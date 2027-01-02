// UITestLaunchSiteLintTests.swift — no UITest may construct its app-under-test with a bare initializer.
//
// W26.vmuitest-blind. `XCUIApplication()` inherits whatever window state the previous run left on disk.
// When that state says "no windows open", SwiftUI never opens `Window("Archive Reader")`, the app comes
// up with a menu bar and nothing else, and EVERY window assertion in the UITest bundle fails with a
// message that reads like a product regression. The seam that prevents it is
// `XCUIApplication.archiveUITestApp()` (see `Tests/ArchiveReaderUITests/UITestLaunch.swift`), and the
// seam only works if every launch site goes through it.
//
// `UITestLaunchTests` (in the UITest bundle) guards the ARGUMENTS the factory seeds. This guards the
// CALL SITES, which is the half that can rot silently: a new UITest file written with a bare
// `XCUIApplication()` passes on a clean guest and fails only once some earlier run has poisoned the
// state — i.e. it fails later, elsewhere, and looks like someone else's bug.
//
// It lives in the UNIT bundle on purpose. This is the app-hosted suite that runs on the host, where
// `#filePath` is a real `/Users/…` path the Debug temporary-exception entitlement can read. The UITest
// runner in the VM builds from the `/Volumes/My Shared Files/repo` mount, which its sandbox cannot read —
// a lint there would have to skip in exactly the lane it is protecting.

import XCTest

final class UITestLaunchSiteLintTests: XCTestCase {

    /// `…/Tests/ArchiveReaderUITests`, derived from this file's own location.
    private static var uiTestSourceDir: URL {
        URL(fileURLWithPath: #filePath)                 // …/Tests/ArchiveReaderTests/<this file>
            .deletingLastPathComponent()                 // …/Tests/ArchiveReaderTests
            .deletingLastPathComponent()                 // …/Tests
            .appendingPathComponent("ArchiveReaderUITests", isDirectory: true)
    }

    /// The file that is ALLOWED to say `XCUIApplication()` — it is the factory.
    private static let factoryFile = "UITestLaunch.swift"

    private func uiTestSources() throws -> [URL] {
        let dir = Self.uiTestSourceDir
        // A build from a mounted repo (the VM) cannot read its own sources from a sandboxed test host.
        // Skip on that specific, checkable condition — never on a read error, which would let a genuine
        // regression pass as "unreadable".
        // W40.a4: the skip is gated on the `/Volumes` mount itself, so an unreadable HOST checkout fails.
        let readable = FileManager.default.isReadableFile(atPath: dir.path)
        try XCTSkipIf(!readable && dir.path.hasPrefix("/Volumes/"),
                      "UITest sources not readable at \(dir.path) — this lint only runs on a host "
                      + "checkout, not on a build from the /Volumes mount inside the GUI VM")
        XCTAssertTrue(readable, "UITest sources not readable at \(dir.path) on a host checkout")
        let all = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        return all.filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
    }

    /// The lint is only meaningful if it actually found the sources it claims to police.
    func testTheLintCanSeeTheUITestSources() throws {
        let files = try uiTestSources()
        XCTAssertGreaterThanOrEqual(files.count, 5,
                                    "expected the ArchiveReaderUITests sources, found \(files.count) at "
                                    + Self.uiTestSourceDir.path)
        XCTAssertTrue(files.contains { $0.lastPathComponent == Self.factoryFile },
                      "\(Self.factoryFile) is the seam this lint exists for; it is missing")
    }

    /// Strip `//` line comments and `/* ... */` block comments from Swift source while preserving
    /// line count and handling ordinary strings (`"..."`), raw strings (`#"..."#`, `##"..."##`, …),
    /// and multiline strings (`"""..."""`, `#"""..."""#`).
    static func stripComments(from source: String) -> String {
        let chars = Array(source)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var i = 0
        var inLineComment = false
        var blockCommentDepth = 0

        func matchTripleQuote(at idx: Int) -> Bool {
            idx + 2 < chars.count && chars[idx] == "\"" && chars[idx + 1] == "\"" && chars[idx + 2] == "\""
        }

        func countHashes(at idx: Int) -> Int {
            var n = 0
            while idx + n < chars.count, chars[idx + n] == "#" { n += 1 }
            return n
        }

        func matchHashes(at idx: Int, count: Int) -> Bool {
            guard count > 0, idx + count <= chars.count else { return count == 0 }
            for k in 0..<count where chars[idx + k] != "#" { return false }
            return true
        }

        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if inLineComment {
                if c == "\n" { inLineComment = false; out.append(c) }
                i += 1
                continue
            }
            if blockCommentDepth > 0 {
                if c == "/", next == "*" { blockCommentDepth += 1; i += 2; continue }
                if c == "*", next == "/" { blockCommentDepth -= 1; i += 2; continue }
                if c == "\n" { out.append(c) }
                i += 1
                continue
            }
            if c == "/", next == "/" { inLineComment = true; i += 2; continue }
            if c == "/", next == "*" { blockCommentDepth = 1; i += 2; continue }

            // Raw or standard string literal: zero or more `#` immediately followed by `"` or `"""`.
            let hashes = countHashes(at: i)
            let quoteStart = i + hashes
            if quoteStart < chars.count, chars[quoteStart] == "\"" {
                let isMultiline = matchTripleQuote(at: quoteStart)
                let delimLen = isMultiline ? 3 : 1
                for k in i..<(quoteStart + delimLen) { out.append(chars[k]) }
                i = quoteStart + delimLen
                while i < chars.count {
                    // Escape sequence inside string: `\` followed by `hashes` `#` chars and one escaped char.
                    if chars[i] == "\\", matchHashes(at: i + 1, count: hashes), i + 1 + hashes < chars.count {
                        let skip = 1 + hashes + 1
                        for k in i..<(i + skip) { out.append(chars[k]) }
                        i += skip
                        continue
                    }
                    if isMultiline {
                        if matchTripleQuote(at: i), matchHashes(at: i + 3, count: hashes) {
                            let endLen = 3 + hashes
                            for k in i..<(i + endLen) { out.append(chars[k]) }
                            i += endLen
                            break
                        }
                    } else {
                        if chars[i] == "\"", matchHashes(at: i + 1, count: hashes) {
                            let endLen = 1 + hashes
                            for k in i..<(i + endLen) { out.append(chars[k]) }
                            i += endLen
                            break
                        }
                    }
                    out.append(chars[i])
                    i += 1
                }
                continue
            }

            out.append(c)
            i += 1
        }
        return String(out)
    }

    /// Return 1-based line numbers of direct `XCUIApplication` constructions in `source` (multiline-aware).
    /// Catches `XCUIApplication()`, `XCUIApplication ()`, `XCUIApplication(bundleIdentifier: ...)`,
    /// `XCUIApplication(url: ...)`, `XCUIApplication.init(...)`, `XCUIApplication\n.init(...)`, and
    /// `.init(...)` assigned to `app` or any variable declared `: XCUIApplication` (S-765).
    static func bareConstructionLines(in source: String) -> [Int] {
        let code = stripComments(from: source)
        var lines: Set<Int> = []

        func lineNumber(of index: String.Index) -> Int {
            1 + code[..<index].filter { $0 == "\n" }.count
        }

        // Collect identifiers explicitly typed as `XCUIApplication` (e.g., `var reader: XCUIApplication!`).
        var appVars: Set<String> = ["app"]
        let declPattern = #"\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*XCUIApplication\b"#
        var searchStart = code.startIndex
        while let match = code.range(of: declPattern, options: .regularExpression, range: searchStart..<code.endIndex) {
            let slice = String(code[match])
            if let nameRange = slice.range(of: #"(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)"#, options: .regularExpression) {
                let name = slice[nameRange].split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
                if !name.isEmpty { appVars.insert(name) }
            }
            searchStart = match.upperBound
        }

        let escapedVars = appVars.sorted().map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let patterns = [
            #"\bXCUIApplication\s*(?:\(|\.\s*init\s*\()"#,
            #":\s*XCUIApplication\s*[!?]?\s*=\s*\.init\s*\("#,
            #"\b(?:"# + escapedVars + #")\s*=\s*\.init\s*\("#,
        ]
        for pattern in patterns {
            var pos = code.startIndex
            while let match = code.range(of: pattern, options: .regularExpression, range: pos..<code.endIndex) {
                lines.insert(lineNumber(of: match.lowerBound))
                pos = match.upperBound
            }
        }
        return lines.sorted()
    }

    /// Convenience single-snippet wrapper for unit tests.
    static func isBareConstruction(_ source: some StringProtocol) -> Bool {
        !bareConstructionLines(in: String(source)).isEmpty
    }

    /// Return 1-based line numbers of `.launch()` calls in `source` that do not pass `-ARUITestRootPath`
    /// (or `UITestLaunch.noRootArguments`) after constructing an app via `archiveUITestApp()` or clearing/
    /// replacing `launchArguments` (S-765). Tracks class inheritance per class declaration.
    static func unguardedLaunchLines(in source: String) -> [Int] {
        let stripped = stripComments(from: source)
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inheritsFixture = false
        var setUpRebuildsAppUnguarded = false
        var inSetUp = false
        var needsRoot = true
        var rootBoundInArgsVar = false
        var braceDepth = 0
        var classBodyDepth: Int? = nil
        var violations: [Int] = []

        let classDeclPattern = #"\bclass\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*([^{]+)"#
        let funcDeclPattern = #"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)"#
        let freshAppPattern = #"\barchiveUITestApp\s*\("#
        let assignArgsPattern = #"\blaunchArguments\s*=(?!=)"#
        let clearArgsPattern = #"\blaunchArguments\s*\.\s*(?:removeAll|remove)\s*\("#
        let launchPattern = #"\.\s*launch\s*\(\s*\)"#
        let rootArgAssignmentPattern = #"(?:\blaunchArguments\s*(?:\+=|=)|\bUITestLaunch\.arguments\s*\(|\bargs\s*(?:\+=|=))[^\n]*(?:"-ARUITestRootPath"|UITestLaunch\.noRootArguments)"#
        let rootArgLiteralInArrayPattern = #"^\s*"-ARUITestRootPath""#

        for (index, line) in lines.enumerated() {
            let depthAtLineStart = braceDepth
            if let range = line.range(of: classDeclPattern, options: .regularExpression) {
                let header = String(line[range])
                inheritsFixture = header.range(of: #"\bFixtureUITestCase\b"#, options: .regularExpression) != nil
                setUpRebuildsAppUnguarded = false
                inSetUp = false
                needsRoot = !inheritsFixture
                rootBoundInArgsVar = false
                classBodyDepth = depthAtLineStart + 1
            }

            // Reset per-method launch tracking only at top-level member `func` declarations (not nested helper funcs).
            let isMemberFunc = classBodyDepth.map { depthAtLineStart == $0 } ?? (depthAtLineStart <= 1)
            if isMemberFunc, let range = line.range(of: funcDeclPattern, options: .regularExpression) {
                let decl = String(line[range])
                inSetUp = decl.contains("setUp")
                rootBoundInArgsVar = false
                needsRoot = (!inheritsFixture) || setUpRebuildsAppUnguarded
            }

            // Only count `"-ARUITestRootPath"` / `UITestLaunch.noRootArguments` when it is actually being
            // placed into launch arguments (including multiline array literals after `launchArguments += [`),
            // never inside an assertion, filter, or unrelated expression.
            let setsRootDirectly =
                line.range(of: rootArgAssignmentPattern, options: .regularExpression) != nil
                || line.range(of: rootArgLiteralInArrayPattern, options: .regularExpression) != nil
            if line.range(of: #"\bargs\s*(?:\+=|=)[^\n]*"-ARUITestRootPath""#, options: .regularExpression) != nil {
                rootBoundInArgsVar = true
            }

            if line.range(of: freshAppPattern, options: .regularExpression) != nil {
                needsRoot = !setsRootDirectly
                if inSetUp && inheritsFixture && needsRoot {
                    setUpRebuildsAppUnguarded = true
                }
            } else if line.range(of: clearArgsPattern, options: .regularExpression) != nil {
                needsRoot = true
            } else if line.range(of: assignArgsPattern, options: .regularExpression) != nil {
                let preservesBase = inheritsFixture && line.range(of: #"=\s*base\s*\+"#, options: .regularExpression) != nil
                let usesBoundArgs = rootBoundInArgsVar && line.range(of: #"\bargs\b"#, options: .regularExpression) != nil
                if !preservesBase && !usesBoundArgs {
                    needsRoot = !setsRootDirectly
                }
            } else if setsRootDirectly {
                needsRoot = false
                if inSetUp { setUpRebuildsAppUnguarded = false }
            }

            if line.range(of: launchPattern, options: .regularExpression) != nil, needsRoot {
                violations.append(index + 1)
            }

            for ch in line {
                if ch == "{" { braceDepth += 1 }
                else if ch == "}" { braceDepth = max(0, braceDepth - 1) }
            }
        }
        return violations
    }

    /// No direct `XCUIApplication` construction outside the factory.
    func testNoUITestConstructsTheAppWithABareInitializer() throws {
        var offenders: [String] = []
        for file in try uiTestSources() where file.lastPathComponent != Self.factoryFile {
            let text = try String(contentsOf: file, encoding: .utf8)
            let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
            for lineNo in Self.bareConstructionLines(in: text) {
                let snippet = lineNo <= rawLines.count
                    ? rawLines[lineNo - 1].trimmingCharacters(in: .whitespaces)
                    : ""
                offenders.append("\(file.lastPathComponent):\(lineNo): \(snippet)")
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "a UITest constructed its app-under-test directly instead of through "
                      + "XCUIApplication.archiveUITestApp() (W26.vmuitest-blind, S-765):\n"
                      + offenders.joined(separator: "\n"))
    }

    /// Every UITest `.launch()` must pass `-ARUITestRootPath` (or inherit `FixtureUITestCase` without
    /// replacing the app or its launch arguments) so a saved real `archiveRootBookmark` is never resolved (S-765).
    func testEveryUITestLaunchSpecifiesARUITestRootPath() throws {
        var offenders: [String] = []
        for file in try uiTestSources() where file.lastPathComponent != Self.factoryFile {
            let text = try String(contentsOf: file, encoding: .utf8)
            for lineNo in Self.unguardedLaunchLines(in: text) {
                offenders.append("\(file.lastPathComponent):\(lineNo)")
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "a UITest called .launch() without -ARUITestRootPath (or UITestLaunch.noRootArguments), "
                      + "which resolves any saved archiveRootBookmark against the real corpus (S-765):\n"
                      + offenders.joined(separator: "\n"))
    }

    /// The lint must be able to FAIL. Prove both detectors fire against every banned spelling.
    func testTheLintDetectsPlantedBareInitializersAndUnguardedLaunches() {
        XCTAssertTrue(Self.isBareConstruction("let app = XCUIApplication()"))
        XCTAssertTrue(Self.isBareConstruction("        app = XCUIApplication()  // with a comment"))
        XCTAssertTrue(Self.isBareConstruction("let app = XCUIApplication ()"))
        XCTAssertTrue(Self.isBareConstruction(#"let app = XCUIApplication(bundleIdentifier: "com.archivelabapp.reader")"#))
        XCTAssertTrue(Self.isBareConstruction("let app = XCUIApplication(url: appURL)"))
        XCTAssertTrue(Self.isBareConstruction("let app = XCUIApplication.init()"))
        XCTAssertTrue(Self.isBareConstruction("let app = XCUIApplication . init(bundleIdentifier: id)"))
        XCTAssertTrue(Self.isBareConstruction("let app = XCUIApplication\n    .init()"))
        XCTAssertTrue(Self.isBareConstruction("app = .init()"))
        XCTAssertTrue(Self.isBareConstruction("let x: XCUIApplication = .init()"))
        XCTAssertTrue(Self.isBareConstruction("var reader: XCUIApplication!\nreader = .init()"))

        // Raw strings with quotes/backslashes must not blind violations on subsequent lines.
        let afterRawString = """
        let marker = #"{"name":"AR-GUI-Fixture","slash":"\\"}"#
        let app = XCUIApplication()
        """
        XCTAssertEqual(Self.bareConstructionLines(in: afterRawString), [2])

        let unguardedSetUp = """
        final class LeakUITests: XCTestCase {
            override func setUp() async throws {
                app = .archiveUITestApp()
                app.launch()
            }
        }
        """
        XCTAssertEqual(Self.unguardedLaunchLines(in: unguardedSetUp), [4],
                       "a launch after archiveUITestApp() without -ARUITestRootPath must fail")

        let replacedArgs = """
        final class SubUITests: FixtureUITestCase {
            func testRelaunch() {
                app.terminate()
                app.launchArguments = UITestLaunch.arguments(["-foo", "bar"])
                app.launch()
            }
        }
        """
        XCTAssertEqual(Self.unguardedLaunchLines(in: replacedArgs), [5],
                       "replacing launchArguments without -ARUITestRootPath must fail even in FixtureUITestCase")

        let clearedArgs = """
        final class ClearUITests: FixtureUITestCase {
            func testClear() {
                app.terminate()
                app.launchArguments.removeAll()
                app.launch()
            }
        }
        """
        XCTAssertEqual(Self.unguardedLaunchLines(in: clearedArgs), [5],
                       "clearing launchArguments must require -ARUITestRootPath again")

        let filterMentionOnly = """
        final class FilterUITests: XCTestCase {
            func testFilter() {
                let app = XCUIApplication.archiveUITestApp()
                let _ = app.launchArguments.filter { $0 != "-ARUITestRootPath" }
                app.launch()
            }
        }
        """
        XCTAssertEqual(Self.unguardedLaunchLines(in: filterMentionOnly), [5],
                       "mentioning -ARUITestRootPath outside an argument assignment must not clear the guard")

        let mixedClassesInOneFile = """
        final class GoodFixtureTests: FixtureUITestCase {
            func testOk() { app.launch() }
        }
        final class BadPlainTests: XCTestCase {
            func testLeak() {
                let app = XCUIApplication.archiveUITestApp()
                app.launch()
            }
        }
        """
        XCTAssertEqual(Self.unguardedLaunchLines(in: mixedClassesInOneFile), [7],
                       "FixtureUITestCase inheritance must be tracked per class, not per file")
    }

    /// …and must NOT fire on the sanctioned spellings the fix itself uses.
    func testTheLintDoesNotFireOnTheSanctionedSpellings() {
        XCTAssertFalse(Self.isBareConstruction("let app = XCUIApplication.archiveUITestApp()"))
        XCTAssertFalse(Self.isBareConstruction(
            "        app = .archiveUITestApp()   // never a bare XCUIApplication() or XCUIApplication(bundleIdentifier:)"))
        XCTAssertFalse(Self.isBareConstruction("// let app = XCUIApplication()"))
        XCTAssertFalse(Self.isBareConstruction("/* XCUIApplication(bundleIdentifier: \"x\") */ let ok = true"))
        XCTAssertFalse(Self.isBareConstruction("    private var app: XCUIApplication!"))
        XCTAssertFalse(Self.isBareConstruction("NSWorkspace.shared.open(url, configuration: .init())"))

        let guardedNoRoot = """
        final class SafeNoRootUITests: XCTestCase {
            func testNoRoot() {
                let app = XCUIApplication.archiveUITestApp()
                app.launchArguments = UITestLaunch.arguments(UITestLaunch.noRootArguments)
                app.launch()
            }
        }
        """
        XCTAssertTrue(Self.unguardedLaunchLines(in: guardedNoRoot).isEmpty)

        let guardedFixture = """
        final class SafeFixtureUITests: FixtureUITestCase {
            func testRelaunch() {
                app.terminate()
                app.launchArguments += ["-ARSwitchProbe", "YES"]
                app.launch()
            }
        }
        """
        XCTAssertTrue(Self.unguardedLaunchLines(in: guardedFixture).isEmpty)
    }
}
