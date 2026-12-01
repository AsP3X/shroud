import Foundation
import Testing
@testable import QwenRunnerKit

/// `manifest.json` in a set folder: one entry per clip, in order, ids unique.
struct ManifestTests {
    private func folder(with json: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("manifest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try json.write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        return dir
    }

    @Test func loadsEntriesInOrder() throws {
        let dir = try folder(with: """
        [{"id":"de-1","file":"de/1.m4a","lang":"de","ref":"Hallo"},
         {"id":"en-1","file":"en/1.wav","lang":"en","ref":""}]
        """)
        let entries = try Manifest.load(from: dir)
        #expect(entries.map(\.id) == ["de-1", "en-1"])
        #expect(entries[0] == ManifestEntry(id: "de-1", file: "de/1.m4a", lang: "de", ref: "Hallo"))
        #expect(entries[1].ref == "")
    }

    @Test func duplicateIDThrows() throws {
        let dir = try folder(with: """
        [{"id":"a","file":"a.wav","lang":"de","ref":"x"},{"id":"a","file":"b.wav","lang":"de","ref":"y"}]
        """)
        #expect(throws: ManifestError.duplicateID("a")) { try Manifest.load(from: dir) }
    }

    @Test func missingManifestThrows() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-set-\(UUID().uuidString)")
        #expect(throws: ManifestError.missing(dir.appendingPathComponent("manifest.json"))) { try Manifest.load(from: dir) }
    }
}
