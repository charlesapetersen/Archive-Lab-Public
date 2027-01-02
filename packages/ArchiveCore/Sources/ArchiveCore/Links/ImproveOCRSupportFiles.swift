import Darwin
import Foundation

/// Descriptor-relative I/O for the private Improve OCR records.
enum ImproveOCRSupportFiles {
    typealias StoreError = ImproveOCRFlagStore.StoreError

    static func isPrivateDirectory(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid() && info.st_mode & 0o777 == 0o700
            && info.st_flags & UInt32(SF_DATALESS) == 0
    }

    static func withDirectory<T>(at url: URL, _ body: (Int32) throws -> T) throws -> T {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw StoreError.io("cannot open \(url.lastPathComponent)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, isPrivateDirectory(info) else {
            throw StoreError.notPrivate(url.lastPathComponent)
        }
        return try body(fd)
    }

    /// A missing record is distinct from an unsafe or incomplete read.
    static func read(_ name: String, in directory: Int32, limit: Int) throws -> Data? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw StoreError.io("cannot open \(name)")
        }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == geteuid(), before.st_mode & 0o177 == 0, before.st_nlink == 1,
              before.st_flags & UInt32(SF_DATALESS) == 0, before.st_size >= 0, before.st_size <= Int64(limit) else {
            throw StoreError.io("unsafe or oversized \(name)")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(limit + 1, 64 * 1024))
        while data.count <= limit {
            let count = Darwin.read(fd, &buffer, min(buffer.count, limit - data.count + 1))
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw StoreError.io("cannot read \(name)")
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        var after = stat()
        guard data.count == Int(before.st_size), fstat(fd, &after) == 0,
              CatalogueReadDirectory.FileVersion(before) == CatalogueReadDirectory.FileVersion(after) else {
            throw StoreError.io("\(name) changed during the read")
        }
        return data
    }
}
