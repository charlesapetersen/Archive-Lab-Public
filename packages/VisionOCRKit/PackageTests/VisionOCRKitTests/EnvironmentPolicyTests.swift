import Foundation
import XCTest
@testable import VisionOCRKit

final class EnvironmentPolicyTests: XCTestCase {
    func testNewspaperWaitReportsPublicCancellation() throws {
        // Hold the first reader slot so the detector reaches its waiting path without launching a model.
        let slot = FileManager.default.temporaryDirectory.appendingPathComponent("visionocr-model-reader.lock")
        let fd = open(slot.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw XCTSkip("Reader slot is busy") }
        let command = NewspaperLayout.Command(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                              arguments: [], environment: [:])
        XCTAssertThrowsError(try NewspaperLayout.run(command, memoryGB: 1, isCancelled: { true })) {
            XCTAssertTrue($0 is CancellationError, "Unexpected error: \($0)")
        }
    }

    func testBuildConfigurationControlsDevelopmentOverrides() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let environment = [
            "VISIONOCR_MODEL_HOME": fixture.path,
            "VISIONOCR_READER_SCRIPT": fixture.appendingPathComponent("reader.py").path,
            "VISIONOCR_HANDS_SCRIPT": fixture.appendingPathComponent("hands.py").path,
            "VISIONOCR_NEWSPAPER_SCRIPT": fixture.appendingPathComponent("newspaper.py").path,
            "VISIONOCR_SCAN_NEWSPAPER_SCRIPT": fixture.appendingPathComponent("scan.py").path,
            "VISIONOCR_MODEL_SOURCE": fixture.path,
        ]
        let testHelper = "/usr/bin/true"
        #if DEBUG
        XCTAssertEqual(Recogniser.helperPath(["VISIONOCR_HELPER": testHelper]), testHelper)
        XCTAssertEqual(ModelRuntime.home(environment).path, fixture.path)
        XCTAssertEqual(ModelRuntime.script(environment)?.lastPathComponent, "reader.py")
        XCTAssertEqual(HandPlacer.script(environment)?.lastPathComponent, "hands.py")
        XCTAssertEqual(NewspaperLayout.script(environment)?.lastPathComponent, "newspaper.py")
        XCTAssertEqual(ScanNewspaperLayout.script(environment)?.lastPathComponent, "scan.py")
        XCTAssertEqual(ModelDownloads.Source.current(environment).release.path, fixture.path)
        #else
        XCTAssertEqual(Recogniser.helperPath(["VISIONOCR_HELPER": testHelper]), Recogniser.helperPath([:]))
        XCTAssertEqual(ModelRuntime.home(environment), ModelRuntime.home([:]))
        XCTAssertEqual(ModelRuntime.script(environment)?.lastPathComponent, "read-model.py")
        XCTAssertEqual(HandPlacer.script(environment)?.lastPathComponent, "place-hands.py")
        XCTAssertEqual(NewspaperLayout.script(environment)?.lastPathComponent, "detect-newspaper.py")
        XCTAssertEqual(ScanNewspaperLayout.script(environment)?.lastPathComponent, "order-scan-newspaper.py")
        XCTAssertEqual(ModelDownloads.Source.current(environment), .published)
        #endif
        XCTAssertEqual(ModelDownloads.Source.current(["VISIONOCR_MODEL_SOURCE": "https://["]), .published)
        XCTAssertEqual(ModelDownloads.Item.newspaperLayout.home([NewspaperLayout.weightsHomeKey: fixture.path]).path,
                       fixture.path)
    }

    func testAmbientEnvironmentCannotSelectNewspaperWeightsFolder() {
        let key = NewspaperLayout.weightsHomeKey
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, FileManager.default.temporaryDirectory.path, 1)
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        XCTAssertNotNil(ProcessInfo.processInfo.environment[key])
        XCTAssertNil(NewspaperLayout.defaultEnvironment[key])
    }

    func testLoginShellUsesOnlySystemExecutables() {
        XCTAssertEqual(Runner.systemLoginShell("/bin/bash"), "/bin/bash")
        XCTAssertEqual(Runner.systemLoginShell("/bin/zsh"), "/bin/zsh")
        XCTAssertEqual(Runner.systemLoginShell("/opt/homebrew/bin/fish"), "/bin/zsh")
        XCTAssertEqual(Runner.systemLoginShell(nil), "/bin/zsh")
    }
}
