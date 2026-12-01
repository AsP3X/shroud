// swift-tools-version:6.1
// The Mac evaluation runner for Shroud's Qwen3-ASR voice-note transcription: compiles the app's own
// pure Swift files (symlinked under Sources/QwenRunnerKit/Shared) against the sherpa-onnx 2.0.3
// macOS shared library and decodes a folder of clips the way the iOS engine does.
// Design: docs/superpowers/specs/2026-12-01-transcription-eval-harness-design.md.
import Foundation
import PackageDescription

// Human: The library is not vendored; it sits in the harness home, `$SHROUD_EVAL_HOME` or the
// Application Support default, under lib/sherpa-onnx-v2.0.3-osx-arm64-shared. The same home holds
// the models and the sets, so one variable moves everything.
// Agent: READS env SHROUD_EVAL_HOME; the -L and -rpath flags point at <home>/lib/.../lib.
let home = ProcessInfo.processInfo.environment["SHROUD_EVAL_HOME"]
    ?? NSHomeDirectory() + "/Library/Application Support/shroud-transcription-eval"
let libraryDir = home + "/lib/sherpa-onnx-v2.0.3-osx-arm64-shared/lib"

let package = Package(
    name: "QwenRunner",
    platforms: [.macOS(.v15)],
    targets: [
        .systemLibrary(name: "SherpaOnnxC", path: "Sources/SherpaOnnxC"),
        .target(
            name: "QwenRunnerKit",
            dependencies: ["SherpaOnnxC"],
            linkerSettings: [
                .linkedLibrary("sherpa-onnx-c-api"),
                .unsafeFlags(["-L", libraryDir, "-Xlinker", "-rpath", "-Xlinker", libraryDir]),
            ]
        ),
        .executableTarget(name: "qwen-runner", dependencies: ["QwenRunnerKit"]),
        .testTarget(name: "QwenRunnerKitTests", dependencies: ["QwenRunnerKit"]),
    ]
)
