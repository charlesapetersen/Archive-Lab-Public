/// Lexical components of a POSIX path. Filesystem APIs recognize slash bytes even
/// when Swift groups a slash with another scalar into one character.
public enum POSIXPath {
    public static func components(_ path: String) -> [String] {
        path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// A nonempty path with no root, empty component, traversal, or C string terminator.
    public static func relativeComponents(_ path: String) -> [String]? {
        guard !path.isEmpty, !path.utf8.contains(0) else { return nil }
        let parts = components(path)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return parts
    }
}
