import Foundation
import Testing
@testable import QwenRunnerKit

/// Nothing is loaded before every catalogue file matches its pinned size and SHA-256.
struct ModelVerifierTests {
    private func home() throws -> EvalHome {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("models/qwen3-0.6b/tokenizer"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("vad"), withIntermediateDirectories: true)
        return EvalHome(environment: ["SHROUD_EVAL_HOME": root.path])
    }

    @Test func aMissingFileIsNamed() throws {
        let home = try home()
        #expect(throws: ModelVerifierError.missing(path: "conv_frontend.onnx")) {
            try ModelVerifier.verify(.qwen3_0_6b, in: home)
        }
    }

    @Test func aWrongSizeIsAMismatch() throws {
        let home = try home()
        try Data(repeating: 1, count: 10).write(to: home.modelDirectory(.qwen3_0_6b).appendingPathComponent("conv_frontend.onnx"))
        #expect(throws: ModelVerifierError.mismatch(path: "conv_frontend.onnx")) {
            try ModelVerifier.verify(.qwen3_0_6b, in: home)
        }
    }

    @Test func sha256MatchesAKnownDigest() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("abc-\(UUID().uuidString)")
        try Data("abc".utf8).write(to: url)
        #expect(try ModelVerifier.sha256(of: url) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
