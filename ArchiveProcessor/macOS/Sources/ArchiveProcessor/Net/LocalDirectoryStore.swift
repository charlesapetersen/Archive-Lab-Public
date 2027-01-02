#if DEBUG
import Darwin
import Foundation

/// The local-filesystem `RelayObjectStore` used for the FileRelay (offline stand-in for Drive).
final class LocalDirectoryStore: RelayObjectStore, @unchecked Sendable {
    private let dir: URL
    init(dir: URL) { self.dir = dir }

    func ensureSessionFolder() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let fd = openDirectory() else { throw POSIXError(.ENOTDIR) }
        close(fd)
    }

    func publishEpoch(_ data: Data) { writeAtomic(RelayObjectFormat.epochMarkerName, data) }

    func listNames() throws -> [String] {
        guard let fd = openDirectory() else { throw POSIXError(.ENOTDIR) }
        guard let stream = fdopendir(fd) else {
            let failure = posixError()
            close(fd)
            throw failure
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw posixError() }
                return names
            }
            let capacity = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(validatingCString: $0)
                }
            }
            if let name, Self.isObjectName(name), !name.hasSuffix(".part") { names.append(name) }
        }
    }

    func readData(_ name: String) -> Data? {
        withObjectDirectory(name) { fd in
            let object = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard object >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: object, closeOnDealloc: true)
            var status = stat()
            guard fstat(object, &status) == 0, Self.isRegular(status) else { return nil }
            // A readable empty object is distinct from an I/O failure during a relay scan.
            do { return try handle.readToEnd() ?? Data() }
            catch { return nil }
        }
    }

    func exists(_ name: String) -> Bool { objectStatus(name) != nil }

    func modificationDate(_ name: String) -> Date? {
        objectStatus(name).map {
            Date(timeIntervalSince1970: Double($0.st_mtimespec.tv_sec) + Double($0.st_mtimespec.tv_nsec) / 1e9)
        }
    }

    func writeAtomic(_ name: String, _ data: Data) {
        withObjectDirectory(name) { fd -> Void? in
            let temporary = ".\(UUID().uuidString).part"
            let object = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard object >= 0 else { return nil }
            defer { _ = unlinkat(fd, temporary, 0) }
            let handle = FileHandle(fileDescriptor: object, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: data)
                try handle.close()
                _ = renameat(fd, temporary, fd, name)
            } catch { return nil }
            return ()
        }
    }

    func delete(_ name: String) {
        withObjectDirectory(name) { fd -> Void? in
            _ = unlinkat(fd, name, 0)
            return ()
        }
    }

    func quarantine(_ name: String) {
        withObjectDirectory(name) { fd -> Void? in
            guard status(fd, name) != nil else { return nil }
            let rejected = ".rejected"
            guard mkdirat(fd, rejected, 0o700) == 0 || errno == EEXIST else { return nil }
            let destination = openat(fd, rejected, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard destination >= 0 else { return nil }
            defer { close(destination) }
            _ = renameatx_np(fd, name, destination, name, UInt32(RENAME_EXCL))
            return ()
        }
    }

    private static func isObjectName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.utf8.contains(47) && !name.utf8.contains(0)
    }

    private func openDirectory() -> Int32? {
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return fd >= 0 ? fd : nil
    }

    @discardableResult
    private func withObjectDirectory<T>(_ name: String, _ operation: (Int32) -> T?) -> T? {
        guard Self.isObjectName(name), let fd = openDirectory() else { return nil }
        defer { close(fd) }
        return operation(fd)
    }

    private func objectStatus(_ name: String) -> stat? {
        withObjectDirectory(name) { status($0, name) }
    }

    private func status(_ fd: Int32, _ name: String) -> stat? {
        var value = stat()
        guard fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0, Self.isRegular(value) else { return nil }
        return value
    }

    private static func isRegular(_ status: stat) -> Bool {
        (status.st_mode & S_IFMT) == S_IFREG && status.st_nlink == 1
    }

    private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
#endif
