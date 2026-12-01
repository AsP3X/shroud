import Foundation
import Testing
@testable import QwenRunnerKit

/// The runner's stand-in model ids agree with the app's, and the app's pinned catalogue compiles
/// into the runner unchanged.
struct CatalogueTests {
    @Test func modelIDsMatchTheApp() {
        #expect(TranscriptionModelID.qwen3_0_6b.rawValue == "qwen3-0.6b")
        #expect(TranscriptionModelID.qwen3_1_7b.rawValue == "qwen3-1.7b")
        #expect(TranscriptionModelID(argument: "1.7b") == .qwen3_1_7b)
        #expect(TranscriptionModelID(argument: "0.6b") == .qwen3_0_6b)
        #expect(TranscriptionModelID(argument: "large") == nil)
    }

    @Test func catalogueHasBothModels() {
        #expect(QwenModelCatalog.spec(for: .qwen3_0_6b)?.files.count == 6)
        #expect(QwenModelCatalog.spec(for: .qwen3_0_6b)?.totalBytes == 987_015_347)
        #expect(QwenModelCatalog.spec(for: .qwen3_1_7b)?.totalBytes == 2_404_222_421)
    }

    @Test func homeDefaultsToApplicationSupport() {
        let home = EvalHome(environment: [:])
        #expect(home.root.path.hasSuffix("Library/Application Support/shroud-transcription-eval"))
        let custom = EvalHome(environment: ["SHROUD_EVAL_HOME": "/x"])
        #expect(custom.modelDirectory(.qwen3_0_6b).path == "/x/models/qwen3-0.6b")
        #expect(custom.vadFile.path == "/x/vad/silero_vad.onnx")
        #expect(custom.libraryDirectory.path == "/x/lib/sherpa-onnx-v2.0.3-osx-arm64-shared")
    }
}
