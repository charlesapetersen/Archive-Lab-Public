import Darwin
import Foundation
import Testing
@testable import ArchiveCore

struct CatalogueCloudSyncTests {
    @Test func conflictNamesAreRecognizedOnlyForCatalogueFiles() {
        let matches = [
            "Scan.pdf (PC’s conflicted copy 2026-12-06).archivesuite.json",
            "Scan.pdf.archivesuite (conflicted copy from PC).json",
            "Scan.pdf 2.archivesuite.json",
            "Scan.pdf.archivesuite.sync-conflict-20261206-120000-ABCD.json",
            "Scan.pdf.sync-conflict-20261206-120000-ABCD.archivesuite.json",
        ]
        for name in matches {
            #expect(CatalogueCloudSync.canonicalName(for: name, inSuiteFolder: false, siblings: []) == "Scan.pdf.archivesuite.json")
        }
        for name in ["containers 2.json", "containers (conflicted copy from A).json",
                     "containers.sync-conflict-20261206-120000-ABCD.json"] {
            #expect(CatalogueCloudSync.canonicalName(for: name, inSuiteFolder: true, siblings: []) == "containers.json")
            #expect(CatalogueCloudSync.canonicalName(for: name, inSuiteFolder: false, siblings: []) == nil)
        }
        for name in ["Box 2.pdf.archivesuite.json", "Scan.pdf.archivesuite.json", "a.sync-conflict-20261206-120000-ABCD.pdf"] {
            #expect(CatalogueCloudSync.canonicalName(for: name, inSuiteFolder: false, siblings: []) == nil)
        }
    }

    @Test(arguments: [false, true])
    func containerCancellationHandlesStagedRevision(afterExchange: Bool) throws {
        let fixture = try ContainerFixture()
        defer { fixture.cleanUp() }
        try fixture.write(ContainerFile())
        let folder = fixture.canonical.deletingLastPathComponent()
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let current = try CatalogueWriter.readCloudContainer(ContainerFile.fileName, descriptor: descriptor)
        let candidate = try ContainerFileStore.encoder.encode(ContainerFile(directory: .init([
            .place: .init("Updated", source: .user)
        ])))
        let before = try CloudCatalogueRevision(current.0, container: true)
        let after = try CloudCatalogueRevision(candidate, container: true)
        let artifact = folder.appendingPathComponent(CloudCatalogueEdge(before: before, after: after).name)
        var validations = 0
        let cancelledValidation = afterExchange ? 3 : 2
        func publish() throws {
            try CatalogueWriter.publishCloudContainer(candidate, replacing: current, descriptor: descriptor) {
                validations += 1
                if validations == cancelledValidation { throw CancellationError() }
            }
        }

        if afterExchange {
            do {
                try publish()
                Issue.record("Expected a recovery error after exchange")
            } catch CatalogueWriter.Failure.recoveryRequired(let name, _) {
                #expect(name == artifact.lastPathComponent)
            }
            #expect(try Data(contentsOf: artifact) == candidate)
        } else {
            #expect(throws: CancellationError.self) { try publish() }
            #expect(!FileManager.default.fileExists(atPath: artifact.path))
        }
        #expect(validations == cancelledValidation)
        let live = try CatalogueWriter.readCloudContainer(ContainerFile.fileName, descriptor: descriptor)
        #expect(live.0 == current.0)
        if !afterExchange {
            #expect(live.1 == current.1)
            try publish()
            #expect(try Data(contentsOf: fixture.canonical) == candidate)
            #expect(try Data(contentsOf: artifact) == current.0)
        }
    }

    @Test func failedCleanupBeforeContainerExchangeReportsTheRetainedCandidate() throws {
        let fixture = try ContainerFixture()
        defer { fixture.cleanUp() }
        try fixture.write(ContainerFile())
        let folder = fixture.canonical.deletingLastPathComponent()
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        let current = try CatalogueWriter.readCloudContainer(ContainerFile.fileName, descriptor: fd)
        let candidate = try ContainerFileStore.encoder.encode(ContainerFile(directory: .init([
            .place: .init("Updated", source: .user)
        ])))
        let before = try CloudCatalogueRevision(current.0, container: true)
        let after = try CloudCatalogueRevision(candidate, container: true)
        let edge = CloudCatalogueEdge(before: before, after: after)
        let artifact = folder.appendingPathComponent(edge.name)
        defer { _ = chflags(artifact.path, 0) }

        do {
            _ = try CatalogueWriter.publishCloudContainer(candidate, replacing: current, descriptor: fd) {
                guard FileManager.default.fileExists(atPath: artifact.path) else { return }
                try #require(chflags(artifact.path, UInt32(UF_IMMUTABLE)) == 0)
                throw CancellationError()
            }
            Issue.record("Expected a recovery error for the retained candidate")
        } catch CatalogueWriter.Failure.recoveryRequired(let name, _) {
            #expect(name == edge.name)
        }

        #expect(try Data(contentsOf: fixture.canonical) == current.0)
        #expect(try Data(contentsOf: artifact) == candidate)
    }

    @Test func containerRunsStartedOnBothDevicesCombineDisjointFields() throws {
        let fixture = try ContainerFixture()
        defer { fixture.cleanUp() }
        try ContainerFileStore.write(ContainerFile(), directory: fixture.root, expecting: nil)
        let original = try Data(contentsOf: fixture.canonical)
        let local = ContainerRun(start: "Scan.pdf", level: .box, fields: .init([.container: .init("Box 4", source: .user)]))
        let remote = ContainerRun(start: "Scan.pdf", level: .box, fields: .init([.boxTitle: .init("Correspondence", source: .user)]))
        try fixture.write(ContainerFile(runs: [local]))
        let first = try Data(contentsOf: fixture.canonical)
        try original.write(to: fixture.canonical, options: .atomic)
        try fixture.write(ContainerFile(runs: [remote]))
        let incoming = try Data(contentsOf: fixture.canonical)
        try incoming.write(to: fixture.copy)
        try first.write(to: fixture.canonical, options: .atomic)

        let writer = try fixture.writer()
        let conflict = try #require(writer.scanCloudConflicts().copies.first)
        let folder = fixture.canonical.deletingLastPathComponent()
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
        let cancelling = CatalogueWriter(reader: writer.reader) { phase in
            if phase == .staged { throw CancellationError() }
        }
        #expect(throws: CancellationError.self) { try cancelling.reconcileCloudCopy(conflict) }
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == names)
        #expect(try Data(contentsOf: fixture.canonical) == first)
        #expect(try Data(contentsOf: fixture.copy) == incoming)

        guard case .merged = try writer.reconcileCloudCopy(conflict) else {
            Issue.record("Both new field values should merge into the same run"); return
        }
        let stored = try #require(ContainerFileStore.load(directory: fixture.root).document)
        #expect(stored.runs.count == 1)
        #expect(stored.runs.first?.fields[.container]?.value == "Box 4")
        #expect(stored.runs.first?.fields[.boxTitle]?.value == "Correspondence")
        #expect(try Data(contentsOf: fixture.copy) == incoming)
    }

    @Test func missingSecondaryParentNeverResurrectsAnEarlierResolution() throws {
        let fixture = try ContainerFixture()
        defer { fixture.cleanUp() }
        func revision(_ place: String, parents: [UUID], extra: String? = nil) throws -> CloudCatalogueRevision {
            let file = ContainerFile(directory: .init([
                .place: .init(place, source: .user),
                .repository: .init(extra ?? "Original", source: .user)
            ]))
            return try CloudCatalogueRevision(
                CloudCatalogueRevision.identified(ContainerFileStore.encoder.encode(file), parents: parents, container: true), container: true)
        }
        let base = try revision("Original", parents: [])
        let left = try revision("Left", parents: [base.id])
        let right = try revision("Right", parents: [base.id])
        let resolved = try revision("Left", parents: [left.id, right.id])
        let remote = try revision("Right", parents: [right.id], extra: "New repository")
        // The missing edge is right → resolved. Older ancestry still connects both branches.
        for (prior, successor) in [(base, left), (base, right), (left, resolved), (right, remote)] {
            let edge = CloudCatalogueEdge(before: prior, after: successor)
            try prior.data.write(to: fixture.canonical.deletingLastPathComponent().appendingPathComponent(edge.name))
        }
        try resolved.data.write(to: fixture.canonical)
        try remote.data.write(to: fixture.copy)
        let writer = try fixture.writer()
        let conflict = try #require(writer.scanCloudConflicts().copies.first)
        #expect(throws: CatalogueCloudSync.Refusal.unrelated) { try writer.reconcileCloudCopy(conflict) }
        #expect(try Data(contentsOf: fixture.canonical) == resolved.data)
        #expect(try Data(contentsOf: fixture.copy) == remote.data)
    }

    @Test func statDatalessFlagPreventsReadAndRestoresThreadPolicy() {
        let url = URL(fileURLWithPath: "/unused/scan.pdf")
        var metadata = stat()
        metadata.st_mode = S_IFREG
        let initialPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        var calls = 0
        func read() -> Int? {
            calls += 1
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
                    == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            return 1
        }
        metadata.st_flags = UInt32(SF_DATALESS)
        #expect(FileStat.fingerprint(for: metadata).isDataless)
        #expect(CloudDrivePolicy.withLocalFile(url, inspect: { metadata }, read) == nil)
        metadata.st_flags = 0
        #expect(!FileStat.fingerprint(for: metadata).isDataless)
        #expect(CloudDrivePolicy.withLocalFile(url, inspect: { metadata }, read) == 1)
        #expect(calls == 1)
        #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == initialPolicy)
    }

    private struct ContainerFixture {
        let root: URL
        let canonical: URL
        let copy: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cloud-container-\(UUID())").resolvingSymlinksInPath()
            let suite = root.appendingPathComponent(".archivesuite")
            try FileManager.default.createDirectory(at: suite, withIntermediateDirectories: true)
            canonical = suite.appendingPathComponent("containers.json")
            copy = suite.appendingPathComponent("containers.sync-conflict-20261206-120000-TEST.json")
        }

        func write(_ file: ContainerFile) throws {
            try ContainerFileStore.write(file, directory: root, expecting: ContainerFileStore.load(directory: root).stamp)
        }

        func writer() throws -> CatalogueWriter {
            CatalogueWriter(reader: try CatalogueReader(grantedRoot: root, rootInstanceID: UUID(), mode: .adopted, allowsPlainPDFEdits: false))
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }
}
