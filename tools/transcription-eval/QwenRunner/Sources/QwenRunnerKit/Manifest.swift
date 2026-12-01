import Foundation

/// One clip of an evaluation set, as `manifest.json` lists it: `file` relative to the manifest's
/// folder, `lang` the app's ISO 639-1 code, `ref` what was said (`""` for a clip with no speech).
nonisolated struct ManifestEntry: Codable, Equatable, Sendable {
    let id: String
    let file: String
    let lang: String
    let ref: String
}

nonisolated enum ManifestError: Error, Equatable {
    case missing(URL)
    case duplicateID(String)
}

/// Reads a set's `manifest.json`: a JSON array of `ManifestEntry`, kept in file order.
// Human: Ids must be unique so two runs on the set compare clip by clip; a duplicate is refused
// rather than silently overwriting a line.
// Agent: READS <folder>/manifest.json; THROWS ManifestError.missing / .duplicateID or a decoding error.
nonisolated enum Manifest {
    static func load(from folder: URL) throws -> [ManifestEntry] {
        let url = folder.appendingPathComponent("manifest.json")
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw ManifestError.missing(url) }
        let entries = try JSONDecoder().decode([ManifestEntry].self, from: Data(contentsOf: url))
        var seen = Set<String>()
        for entry in entries where !seen.insert(entry.id).inserted {
            throw ManifestError.duplicateID(entry.id)
        }
        return entries
    }
}
