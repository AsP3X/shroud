import Foundation

/// What the model is told about the language: nothing (the phone's "Automatic"), each clip's
/// manifest language (the pin case), or one fixed code for every clip.
nonisolated enum LanguageMode: Equatable, Sendable {
    case auto
    case manifest
    case fixed(String)

    init(argument: String) {
        switch argument {
        case "auto": self = .auto
        case "manifest": self = .manifest
        default: self = .fixed(argument)
        }
    }

    var description: String {
        switch self {
        case .auto: "auto"
        case .manifest: "manifest"
        case let .fixed(code): code
        }
    }
}

nonisolated enum RunOptionsError: Error, CustomStringConvertible {
    case usage(String)

    var description: String {
        switch self {
        case let .usage(message): message
        }
    }
}

/// The command line of `qwen-runner`.
// Agent: PURE; parse THROWS RunOptionsError.usage with a sentence naming the flag.
nonisolated struct RunOptions: Sendable {
    static let usage = """
    usage: qwen-runner --set <folder with manifest.json> --out <run.jsonl> --model 0.6b|1.7b
                       [--language auto|manifest|<iso code>] [--threads N] [--print]
    """

    let set: URL
    let out: URL
    let model: TranscriptionModelID
    var language: LanguageMode = .auto
    var threads: Int = QwenDecodeSettings.threads
    var print = false

    static func parse(_ arguments: [String]) throws -> RunOptions {
        var set: URL?
        var out: URL?
        var model: TranscriptionModelID?
        var language = LanguageMode.auto
        var threads = QwenDecodeSettings.threads
        var print = false
        var rest = arguments[...]
        func value(_ flag: String) throws -> String {
            guard let next = rest.popFirst() else { throw RunOptionsError.usage("\(flag) needs a value.\n\(usage)") }
            return next
        }
        while let flag = rest.popFirst() {
            switch flag {
            case "--set": set = URL(fileURLWithPath: try value(flag), isDirectory: true)
            case "--out": out = URL(fileURLWithPath: try value(flag))
            case "--model":
                let name = try value(flag)
                guard let id = TranscriptionModelID(argument: name) else {
                    throw RunOptionsError.usage("--model must be 0.6b or 1.7b, not \(name).")
                }
                model = id
            case "--language": language = LanguageMode(argument: try value(flag))
            case "--threads":
                let text = try value(flag)
                guard let count = Int(text), count > 0 else { throw RunOptionsError.usage("--threads must be a positive number, not \(text).") }
                threads = count
            case "--print": print = true
            default: throw RunOptionsError.usage("Unknown flag \(flag).\n\(usage)")
            }
        }
        guard let set, let out, let model else { throw RunOptionsError.usage("--set, --out and --model are required.\n\(usage)") }
        return RunOptions(set: set, out: out, model: model, language: language, threads: threads, print: print)
    }

    /// The language name Qwen3-ASR is told for `entry`, or nil to let it detect: nil for `.auto`,
    /// and for a code Qwen3-ASR lacks (`uk`, `he`, `nb`, `ca`, `hr`) in either other mode.
    static func hint(for entry: ManifestEntry, mode: LanguageMode) -> String? {
        switch mode {
        case .auto: nil
        case .manifest: QwenLanguage.name(for: entry.lang)
        case let .fixed(code): QwenLanguage.name(for: code)
        }
    }
}
