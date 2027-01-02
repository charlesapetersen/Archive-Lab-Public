import Foundation

// MARK: - The level map, Route B (W47.ct-spec; `SPEC/containers.md` §The level map)
//
// What each depth of a folder tree names, confirmed once per root and stored at
// `<root>/.archivesuite/container-levels.json`. Pre-filling it from the names, and splitting a name into fields, are
// `W47.ct-infer`'s.

/// What a directory in the tree names.
public enum ContainerLevelRole: String, Sendable, CaseIterable, Codable {
    case repository, collection, accession, series, box, folder
    /// Names no field. In `levels` it occupies its depth; as an override it is a workflow folder and does not count.
    case ignore
}

public struct ContainerLevelMap: Equatable, Sendable {
    public static let fileName = "container-levels.json"
    public static let schemaVersion = 2

    public struct Override: Equatable, Sendable, Codable {
        public var role: ContainerLevelRole
        /// The role of the subfolders' depth, one of `levels`.
        public var children: ContainerLevelRole?

        public init(role: ContainerLevelRole, children: ContainerLevelRole? = nil) {
            self.role = role
            self.children = children
        }

        private enum CodingKeys: String, CodingKey { case role, children }

        public init(from decoder: Decoder) throws {
            try decoder.refuseUnknownKeys(["role", "children"])
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(role: try c.decode(ContainerLevelRole.self, forKey: .role),
                      children: try c.decodeIfPresent(ContainerLevelRole.self, forKey: .children))
        }
    }

    /// The role of each depth below the root, the first for its direct subfolders.
    public var levels: [ContainerLevelRole]
    /// Relative directory path (names joined by `/`, as written) to its own role.
    public var overrides: [String: Override]
    public var convention: ContainerConvention
    public var updatedAt: Date?

    public init(levels: [ContainerLevelRole], overrides: [String: Override] = [:],
                convention: ContainerConvention = .automatic, updatedAt: Date? = nil) {
        self.levels = levels
        self.overrides = overrides
        self.convention = convention
        self.updatedAt = updatedAt
    }

    /// The role of each directory on `components` (the path below the root, top first); nil past the map.
    public func roles(for components: [String]) -> [ContainerLevelRole?] {
        mapLevels(for: components) { _, _, role in role }
    }

    /// The depth and role a directory takes. An ignored override has a role but occupies no depth.
    func mapLevels<T>(for components: [String], _ transform: (Int, Int?, ContainerLevelRole?) -> T) -> [T] {
        var next = 0
        return components.indices.map { i in
            let path = components[0...i].joined(separator: "/")
            if let override = overrides[path] {
                let depth = override.role == .ignore ? nil : (index(of: override.role, from: next) ?? next)
                let after = depth.map { $0 + 1 } ?? next
                next = override.children.flatMap { index(of: $0, from: after) } ?? after
                return transform(i, depth, override.role)
            }
            let depth = next
            next += 1
            return transform(i, depth, depth < levels.count ? levels[depth] : nil)
        }
    }

    /// The first depth at or after `from` with `role`, else the first anywhere (a role repeated in `levels`, such as
    /// two series depths, resolves to the one at hand).
    private func index(of role: ContainerLevelRole, from: Int) -> Int? {
        levels.indices.first { $0 >= from && levels[$0] == role } ?? levels.firstIndex(of: role)
    }
}

extension ContainerLevelMap: Codable {
    private enum CodingKeys: String, CodingKey { case schemaVersion, levels, overrides, convention, updatedAt }

    // Strict: a role or key this build does not know makes the whole map unreadable, so it is left alone rather than
    // read wrongly or overwritten.
    public init(from decoder: Decoder) throws {
        try decoder.refuseUnknownKeys(["schemaVersion", "levels", "overrides", "convention", "updatedAt"])
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.levels = try c.decode([ContainerLevelRole].self, forKey: .levels)
        self.overrides = try c.decodeIfPresent([String: Override].self, forKey: .overrides) ?? [:]
        self.convention = try c.decodeIfPresent(ContainerConvention.self, forKey: .convention) ?? .automatic
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ContainerLevelMap.schemaVersion, forKey: .schemaVersion)
        try c.encode(levels, forKey: .levels)
        try c.encode(overrides, forKey: .overrides)
        if convention != .automatic { try c.encode(convention, forKey: .convention) }
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}
