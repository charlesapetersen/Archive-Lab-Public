import Foundation

/// Weight digests and sizes come from the exact Hugging Face revisions' LFS metadata.
/// Other files were checked against the revision tree's Git blob IDs before hashing.
/// File names are relative to the model's subfolder (for example LightOnOCR's 8bit/).
enum CoreMLXModelFiles {
    private struct Manifest: Decodable, Sendable {
        let repo: String
        let revision: String
        let subpath: String
        let entries: [String: LocalModelSupervisor.PinnedFile]
    }

    private static let manifests: [Manifest] = {
        guard let url = Bundle.main.url(forResource: "CoreMLXModelFiles", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([Manifest].self, from: data) else { return [] }
        return decoded
    }()

    static func files(repo: String, revision: String, subpath: String?) -> [String: LocalModelSupervisor.PinnedFile] {
        manifests.first { $0.repo == repo && $0.revision == revision && $0.subpath == (subpath ?? "") }?.entries ?? [:]
    }
}
