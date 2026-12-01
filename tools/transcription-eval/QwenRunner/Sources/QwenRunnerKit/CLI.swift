import Foundation
import SherpaOnnxC

/// The command-line entry, inside the Kit so every other type can stay internal and testable.
// Human: `--version` only proves the library links. Usage and start-up failures print one sentence
// to stderr and exit 2; a run that finished with unreadable clips exits 1; otherwise 0.
// Agent: CALLS RunOptions.parse, Run.execute; WRITES stderr; RETURNS the exit code.
public enum CLI {
    public static func main(_ arguments: [String], stderr: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }) -> Int32 {
        if arguments.contains("--version") {
            print("sherpa-onnx \(String(cString: SherpaOnnxGetVersionStr())) (\(String(cString: SherpaOnnxGetGitSha1())))")
            return 0
        }
        do {
            let options = try RunOptions.parse(arguments)
            return try Run.execute(options, home: EvalHome(), log: stderr)
        } catch let error as RunOptionsError {
            stderr(error.description)
        } catch let error as ModelVerifierError {
            switch error {
            case let .missing(path): stderr("Model file missing: \(path). See tools/transcription-eval/README.md for the home layout.")
            case let .mismatch(path): stderr("Model file \(path) does not match the catalogue's size or SHA-256; do not use it.")
            }
        } catch let error as ManifestError {
            switch error {
            case let .missing(url): stderr("No manifest at \(url.path).")
            case let .duplicateID(id): stderr("The manifest lists the id \(id) twice.")
            }
        } catch {
            stderr("The run could not start: \(error)")
        }
        return 2
    }
}
