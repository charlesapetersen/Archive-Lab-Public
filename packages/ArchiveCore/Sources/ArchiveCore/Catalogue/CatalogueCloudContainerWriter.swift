import Darwin
import Foundation

extension CatalogueWriter {
    static func supportsContainerExchange(on descriptor: Int32) -> Bool {
        var filesystem = statfs()
        guard fstatfs(descriptor, &filesystem) == 0, filesystem.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        struct Capabilities {
            var length: UInt32 = 0
            var volume = vol_capabilities_attr_t()
        }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_CAPABILITIES)
        var result = Capabilities()
        guard fgetattrlist(descriptor, &request, &result, MemoryLayout<Capabilities>.size, 0) == 0 else { return false }
        let swap = UInt32(VOL_CAP_INT_RENAME_SWAP)
        return result.volume.capabilities.1 & result.volume.valid.1 & swap != 0
    }

    static func readCloudContainer(_ name: String, descriptor: Int32) throws
        -> (Data, CatalogueReadDirectory.FileVersion) {
        let before = try containerStat(name, descriptor: descriptor)
        guard before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_flags & UInt32(SF_DATALESS) == 0 else { throw CatalogueCloudSync.Refusal.unreadable }
        let fd = openat(descriptor, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw CatalogueCloudSync.Refusal.unreadable }
        defer { close(fd) }
        var opened = stat()
        let version = CatalogueReadDirectory.FileVersion(before)
        guard fstat(fd, &opened) == 0, CatalogueReadDirectory.FileVersion(opened) == version else {
            throw CatalogueCloudSync.Refusal.changed
        }
        let data = try ContainerFileStore.cloudDocument(from: fd, stat: opened)
        guard try CatalogueReadDirectory.FileVersion(containerStat(name, descriptor: descriptor)) == version else {
            throw CatalogueCloudSync.Refusal.changed
        }
        return (data, version)
    }

    /// Shared by ordinary container edits and sync resolution. Caller holds the container folder lock and
    /// the thread's no-materialization policy. The displaced name is both a recovery copy and a history edge.
    @discardableResult
    static func publishCloudContainer(_ data: Data, replacing current: (Data, CatalogueReadDirectory.FileVersion),
                                      descriptor: Int32, didExchange: () -> Void = {},
                                      validate: () throws -> Void) throws -> stat {
        let name = ContainerFile.fileName
        guard supportsContainerExchange(on: descriptor) else { throw Failure.unsupportedVolume }
        let before = try CloudCatalogueRevision(current.0, container: true)
        let after = try CloudCatalogueRevision(data, container: true)
        let edge = CloudCatalogueEdge(before: before, after: after)
        try validate()
        guard faccessat(descriptor, name, W_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 else {
            throw Failure.io(operation: "check container write access", code: errno)
        }
        let old = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard old >= 0 else { throw CatalogueCloudSync.Refusal.changed }
        defer { close(old) }
        var oldInfo = stat()
        guard fstat(old, &oldInfo) == 0, CatalogueReadDirectory.FileVersion(oldInfo) == current.1 else {
            throw CatalogueCloudSync.Refusal.changed
        }
        let fd = openat(descriptor, edge.name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.io(operation: "stage container revision", code: errno) }
        let stage = StagedCatalogueFile(name: edge.name, fd: fd, parent: descriptor)
        var exchanged = false
        defer { close(fd) }
        do {
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw Failure.io(operation: "write container revision", code: count == 0 ? EIO : errno) }
                    offset += count
                }
            }
            do {
                try copyReplacementMetadata(from: old, info: oldInfo, to: fd)
            } catch Failure.changedDuringSave {
                throw CatalogueCloudSync.Refusal.changed
            }
            guard fsync(fd) == 0, fsync(descriptor) == 0 else {
                throw Failure.io(operation: "flush container revision", code: errno)
            }
            var written = stat()
            guard fstat(fd, &written) == 0 else { throw CatalogueCloudSync.Refusal.changed }
            let staged = try readCloudContainer(edge.name, descriptor: descriptor)
            try validate()
            guard staged.0 == data, staged.1 == CatalogueReadDirectory.FileVersion(written),
                  try CatalogueReadDirectory.FileVersion(containerStat(name, descriptor: descriptor)) == current.1,
                  try CatalogueReadDirectory.FileVersion(containerStat(edge.name, descriptor: descriptor)) == staged.1 else {
                throw CatalogueCloudSync.Refusal.changed
            }
            try swapContainer(edge.name, descriptor: descriptor)
            exchanged = true
            didExchange()
            let published = try CatalogueReadDirectory.FileVersion(containerStat(name, descriptor: descriptor))
            let displaced = try CatalogueReadDirectory.FileVersion(containerStat(edge.name, descriptor: descriptor))
            guard published.identity == staged.1.identity else { throw CatalogueCloudSync.Refusal.changed }
            do {
                let live = try readCloudContainer(name, descriptor: descriptor)
                let saved = try readCloudContainer(edge.name, descriptor: descriptor)
                guard live.0 == data, live.1 == published, saved.0 == current.0, saved.1 == displaced,
                      displaced.matchesAcrossRename(current.1, ignoringDocumentTracking: true) else { throw CatalogueCloudSync.Refusal.changed }
                try validate()
                let verified = try containerStat(name, descriptor: descriptor)
                guard CatalogueReadDirectory.FileVersion(verified) == published,
                      try CatalogueReadDirectory.FileVersion(containerStat(edge.name, descriptor: descriptor)) == displaced,
                      fsync(descriptor) == 0 else { throw CatalogueCloudSync.Refusal.changed }
                return verified
            } catch {
                if try CatalogueReadDirectory.FileVersion(containerStat(name, descriptor: descriptor)) == published,
                   try CatalogueReadDirectory.FileVersion(containerStat(edge.name, descriptor: descriptor)) == displaced {
                    try swapContainer(edge.name, descriptor: descriptor)
                    _ = fsync(descriptor)
                }
                throw error
            }
        } catch {
            guard exchanged || !stage.discard() else { throw error }
            throw Failure.recoveryRequired(artifact: edge.name, reason: error.localizedDescription)
        }
    }

    private static func containerStat(_ name: String, descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw Failure.io(operation: "inspect container revision", code: errno)
        }
        return info
    }

    private static func swapContainer(_ artifact: String, descriptor: Int32) throws {
        guard renameatx_np(descriptor, artifact, descriptor, ContainerFile.fileName, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure.io(operation: "exchange container revision", code: errno)
        }
    }
}

/// An exclusively created history file. Finish it while the parent descriptor and its lock are still held.
struct StagedCatalogueFile {
    let name: String
    let fd: Int32
    let parent: Int32

    @discardableResult
    func finish(keeping: Bool) -> Bool {
        defer { close(fd) }
        return keeping || discard()
    }

    func discard() -> Bool {
        // A sync provider can replace the name even while cooperating writers hold the lock.
        var opened = stat()
        var named = stat()
        guard fstat(fd, &opened) == 0 else { return false }
        guard fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard CatalogueReadDirectory.Identity(opened) == CatalogueReadDirectory.Identity(named),
              unlinkat(parent, name, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { return false }
        _ = fsync(parent)
        return true
    }
}
