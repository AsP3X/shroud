# Transcription Evaluation Harness Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Measure the word error rate of the app's Qwen3-ASR decode pipeline on Niklas's own voice notes on the Mac, and compare two runs clip by clip, so options A to D of the 2026-12-01 quality plan get before-and-after numbers.

**Architecture:** A SwiftPM command-line tool (`qwen-runner`) compiles the app's own pure Swift files by symlink (segment packing, output cleaning, joining, language names, model catalogue, and a new shared constants file) against the sherpa-onnx 2.0.3 macOS library, mirrors the engine's decode loop, and writes one JSON line per clip. A Python 3.9 scorer normalises text, computes WER/CER per clip and language, and compares runs with a paired bootstrap. Audio, references and transcripts live under `$SHROUD_EVAL_HOME`, never in the repository.

**Tech Stack:** Swift 6.4 / SwiftPM (macOS 15), sherpa-onnx 2.0.3 C API + ONNX Runtime 1.28.2 dylibs, AVFoundation for audio decoding, Python 3.9 standard library (`unicodedata`, `json`, `random`, `unittest`), macOS `say` for the smoke set.

**Spec:** `docs/superpowers/specs/2026-12-01-transcription-eval-harness-design.md`

## Global Constraints

- Harness home: `$SHROUD_EVAL_HOME`, default `~/Library/Application Support/shroud-transcription-eval`; models at `models/qwen3-0.6b`, `models/qwen3-1.7b`; VAD at `vad/silero_vad.onnx`; library at `lib/sherpa-onnx-v2.0.3-osx-arm64-shared/{lib,include}`.
- No audio, reference or hypothesis text under the repository; `.build/` of the package is ignored.
- Model files are verified against `QwenModelCatalog` (size and SHA-256) before any load.
- Engine constants exist once, in `QwenDecodeSettings.swift` in the app; the runner symlinks it.
- Swift files carry `// Human:` / `// Agent:` comments; no force unwraps, casts or `try!` outside tests; no deprecated APIs.
- Commits only on Niklas's request, prefixed `TASK:` / `CHORE:` / `DOCS:`, no AI attribution.
- Test commands. iOS: `xcodebuild test -project ios/shroud.xcodeproj -scheme shroud -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.0' -only-testing:shroudTests/<Suite>`. Runner: `cd tools/transcription-eval/QwenRunner && swift test`. Scorer: `cd tools/transcription-eval && python3 -m unittest -v test_score`.

## Review Focus

1. **A clip with no speech** (pocket recording, silent clip): the runner writes `hyp` `""`; the scorer counts it as 0/0 when the reference is empty and as a "no speech found" clip when it is not. → Tasks 4 and 5.
2. **A manifest language Qwen3-ASR lacks** (`uk`, `he`, `nb`, `ca`, `hr`) under `--language manifest`: the model is told nothing and the line says `"hint":"detect"`. → Task 4.
3. **An audio file Core Audio cannot read**: the run continues, writes `{"id":…,"error":"unreadable"}`, and exits 1 at the end. → Tasks 3 and 4.
4. **Two runs over different clip sets**: the scorer refuses, names the ids missing on each side, exits 2. → Task 5.
5. **A 45 s clip**: more than one stretch, every stretch within the 20 s cap, `stretches` and `pieces` recorded, and the full text present. → Task 4 (smoke passage in Task 6).

---

### Task 1: `QwenDecodeSettings` in the app

**Files:**
- Create: `ios/shroud/Services/Transcription/QwenDecodeSettings.swift`
- Modify: `ios/shroud/Services/Transcription/SherpaQwenEngine.swift` (statics at lines 55–96, `build` at lines 505–552)
- Test: `ios/shroudTests/QwenDecodeSettingsTests.swift`

**Interfaces:**
- Produces: `nonisolated enum QwenDecodeSettings` with `static let` members `maxSegmentSeconds: Float = 20`, `vadMaxSpeechSeconds: Float = 15`, `minSilenceSeconds: Float = 0.5`, `minSpeechSeconds: Float = 0.25`, `vadThreshold: Float = 0.5`, `vadWindowSize = 512`, `threads = 4`, `maxNewTokens = 256`, `maxTotalLen = 512`, `temperature: Float = 1e-6`, `topP: Float = 0.8`, `seed = 42`, `hotwords = ""`, `decodingMethod = "greedy_search"`, `maxActivePaths = 4`, `featureDim = 80`, `sampleRate = 16_000`, `languageOption = "language"`, `vadBufferSeconds: Float = 60`, and `static var maxSegmentSamples: Int { Int(maxSegmentSeconds) * sampleRate }`.
- `SherpaQwenEngine.maxSegmentSeconds`, `.vadMaxSpeechSeconds`, `.minSilenceSeconds`, `.minSpeechSeconds`, `.vadThreshold`, `.vadWindowSize`, `.threads`, `.maxNewTokens` stay as forwards to the settings.

- [ ] **Step 1: Write the failing test**

```swift
import Testing
@testable import shroud

struct QwenDecodeSettingsTests {
    @Test func valuesAreTheEnginesTuning() {
        #expect(QwenDecodeSettings.maxSegmentSeconds == 20)
        #expect(QwenDecodeSettings.vadMaxSpeechSeconds == 15)
        #expect(QwenDecodeSettings.minSilenceSeconds == 0.5)
        #expect(QwenDecodeSettings.minSpeechSeconds == 0.25)
        #expect(QwenDecodeSettings.vadThreshold == 0.5)
        #expect(QwenDecodeSettings.vadWindowSize == 512)
        #expect(QwenDecodeSettings.threads == 4)
        #expect(QwenDecodeSettings.maxNewTokens == 256)
        #expect(QwenDecodeSettings.maxTotalLen == 512)
        #expect(QwenDecodeSettings.sampleRate == 16_000)
        #expect(QwenDecodeSettings.maxSegmentSamples == 320_000)
    }

    @Test func theEngineForwardsToTheSettings() {
        #expect(SherpaQwenEngine.maxSegmentSeconds == QwenDecodeSettings.maxSegmentSeconds)
        #expect(SherpaQwenEngine.vadWindowSize == QwenDecodeSettings.vadWindowSize)
        #expect(SherpaQwenEngine.threads == QwenDecodeSettings.threads)
        #expect(SherpaQwenEngine.maxNewTokens == QwenDecodeSettings.maxNewTokens)
    }
}
```

- [ ] **Step 2: Run it to verify it fails**

Run the iOS test command with `-only-testing:shroudTests/QwenDecodeSettingsTests`.
Expected: build error "cannot find 'QwenDecodeSettings' in scope".

- [ ] **Step 3: Create `QwenDecodeSettings.swift`** with the members above, the engine's doc comments moved onto them, and a `// Human:` note that the Mac harness compiles the file by symlink and Android's twins are `SherpaQwenEngine.kt`'s constants.

- [ ] **Step 4: Point the engine at it.** The eight statics become `nonisolated static let maxSegmentSeconds = QwenDecodeSettings.maxSegmentSeconds` etc.; `maxSegmentSamples`, `languageOption`, `vadBufferSeconds`, `sampleRate` (keep `TranscriptionPCM.sampleRate` and assert nothing; use `QwenDecodeSettings.sampleRate`) and every literal in `build` (`512`, `1e-6`, `0.8`, `42`, `""`, `80`, `"greedy_search"`, `4`) read the settings.

- [ ] **Step 5: Run the test and the engine suites**

Run with `-only-testing:shroudTests/QwenDecodeSettingsTests -only-testing:shroudTests/SherpaQwenEngineTests -only-testing:shroudTests/QwenSegmentsTests`.
Expected: all pass.

---

### Task 2: Runner package skeleton

**Files:**
- Create: `tools/transcription-eval/QwenRunner/Package.swift`
- Create: `tools/transcription-eval/QwenRunner/Sources/SherpaOnnxC/module.modulemap`, `.../SherpaOnnxC/c-api.h` (symlink to `ios/Vendor/SherpaOnnx/iphoneos/SherpaOnnxC.framework/Headers/sherpa-onnx/c-api/c-api.h`)
- Create: symlinks in `tools/transcription-eval/QwenRunner/Sources/QwenRunnerKit/Shared/` to the six app files and `SherpaOnnx.swift` named in the spec
- Create: `tools/transcription-eval/QwenRunner/Sources/QwenRunnerKit/TranscriptionModelID.swift`, `.../QwenRunnerKit/EvalHome.swift`
- Create: `tools/transcription-eval/QwenRunner/Sources/qwen-runner/main.swift` (prints the library version for now)
- Test: `tools/transcription-eval/QwenRunner/Tests/QwenRunnerKitTests/CatalogueTests.swift`
- Modify: `.gitignore` (add `/tools/transcription-eval/QwenRunner/.build/`)

**Interfaces:**
- Produces: library target `QwenRunnerKit` (everything testable), executable `qwen-runner`, system library `SherpaOnnxC`.
- `enum TranscriptionModelID: String { case qwen3_0_6b = "qwen3-0.6b"; case qwen3_1_7b = "qwen3-1.7b" }` with `var family: TranscriptionModelFamily { .qwen3 }`, `enum TranscriptionModelFamily { case whisper, qwen3 }`, and `init?(argument: String)` accepting `"0.6b"` / `"1.7b"`.
- `struct EvalHome { let root: URL; init(environment: [String: String] = ProcessInfo.processInfo.environment); var libraryDirectory: URL; func modelDirectory(_ id: TranscriptionModelID) -> URL; var vadFile: URL }` with the paths of the Global Constraints.
- `Package.swift` reads `SHROUD_EVAL_HOME` the same way for `-L`/`-rpath`.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func modelIDsMatchTheApp() {
    #expect(TranscriptionModelID.qwen3_0_6b.rawValue == "qwen3-0.6b")
    #expect(TranscriptionModelID(argument: "1.7b") == .qwen3_1_7b)
    #expect(TranscriptionModelID(argument: "large") == nil)
}
@Test func catalogueHasBothModels() {
    #expect(QwenModelCatalog.spec(for: .qwen3_0_6b)?.files.count == 6)
    #expect(QwenModelCatalog.spec(for: .qwen3_1_7b)?.totalBytes == 2_404_222_421)
}
@Test func homeDefaultsToApplicationSupport() {
    let home = EvalHome(environment: [:])
    #expect(home.root.path.hasSuffix("Library/Application Support/shroud-transcription-eval"))
    #expect(EvalHome(environment: ["SHROUD_EVAL_HOME": "/x"]).modelDirectory(.qwen3_0_6b).path == "/x/models/qwen3-0.6b")
}
```

- [ ] **Step 2: Run `swift test`; expected: build fails, no such module / types.**
- [ ] **Step 3: Write `Package.swift`** (swift-tools-version 6.1, `platforms: [.macOS(.v15)]`), the modulemap `module SherpaOnnxC [system] { header "c-api.h"; export * }`, the symlinks (relative paths), `TranscriptionModelID.swift`, `EvalHome.swift`; the executable links `sherpa-onnx-c-api` with `-L <home>/lib/.../lib` and `-rpath` the same.
- [ ] **Step 4: `swift test` passes; `swift run qwen-runner --version` prints `sherpa-onnx 2.0.3`.**

---

### Task 3: Manifest, audio loading, run records

**Files:**
- Create: `Sources/QwenRunnerKit/Manifest.swift`, `AudioLoader.swift`, `RunRecord.swift`
- Test: `Tests/QwenRunnerKitTests/ManifestTests.swift`, `AudioLoaderTests.swift`, `RunRecordTests.swift`

**Interfaces:**
- `struct ManifestEntry: Codable, Equatable { let id: String; let file: String; let lang: String; let ref: String }`; `enum Manifest { static func load(from folder: URL) throws -> [ManifestEntry] }` reads `manifest.json`, throws `ManifestError.duplicateID(String)` and `ManifestError.missing(URL)`.
- `enum AudioLoader { static func load16k(_ url: URL) throws -> [Float] }` via `AVAudioFile` + `AVAudioConverter` to 16 kHz mono Float32; throws `AudioLoaderError.unreadable`.
- `struct ClipRecord: Codable { id, lang, ref, hyp, hint, model: String; seconds, decodeSeconds, rtf: Double; stretches, pieces: Int }`, `struct FailedClip: Codable { id: String; error: String }`, `struct RunHeader: Codable { model, language: String; threads: Int; settings: [String: Double] }`; `enum JSONL { static func line<T: Encodable>(_ value: T) throws -> String }` (one line, sorted keys, no pretty print).

- [ ] **Step 1: Tests:** a manifest with two entries loads in order; a duplicate id throws; `load16k` on a 1 s 440 Hz WAV written at 44.1 kHz by `AVAudioFile` in a temp folder returns 15 900…16 100 samples; a random file throws `unreadable`; `JSONL.line` of a `ClipRecord` has no newline and contains `"id":"a"`.
- [ ] **Step 2: run, expect failures (types missing). Step 3: implement. Step 4: `swift test` passes.**

---

### Task 4: Model verification, the engine mirror, and the CLI

**Files:**
- Create: `Sources/QwenRunnerKit/ModelVerifier.swift`, `EvalEngine.swift`, `RunOptions.swift`, `Run.swift`
- Modify: `Sources/qwen-runner/main.swift`
- Test: `Tests/QwenRunnerKitTests/ModelVerifierTests.swift`, `RunOptionsTests.swift`

**Interfaces:**
- `enum ModelVerifier { static func verify(_ id: TranscriptionModelID, in home: EvalHome) throws }` checks every `PinnedFile` of `QwenModelCatalog.spec(for:)` and the VAD by size then SHA-256 (CryptoKit); throws `ModelVerifierError.mismatch(path: String)` / `.missing(path: String)`.
- `enum LanguageMode: Equatable { case auto, manifest, fixed(String) }` with `init?(argument:)`; `struct RunOptions { set: URL; out: URL; model: TranscriptionModelID; language: LanguageMode; threads: Int; print: Bool; static func parse(_ args: [String]) throws -> RunOptions }`; `static func hint(for entry: ManifestEntry, mode: LanguageMode) -> String?` returns `QwenLanguage.name(for:)` of the chosen code, nil for `.auto` or an unsupported code.
- `final class EvalEngine { init(model: TranscriptionModelID, home: EvalHome, threads: Int) throws; func transcribe(_ pcm: [Float], language: String?) -> (text: String, stretches: Int, pieces: Int) }` — the mirror of `SherpaQwenEngine.findSpeech` / `segmentAndDecode` / `build`, every value from `QwenDecodeSettings`, C API called directly as the engine does (nil → `EvalEngineError.loadFailed`).
- `enum Run { static func execute(_ options: RunOptions, home: EvalHome, log: (String) -> Void) throws -> Int32 }` writes the header line then one line per clip; returns 1 if any clip failed.

- [ ] **Step 1: Tests:** `verify` on a temp home with a wrong-size `conv_frontend.onnx` throws `.mismatch(path: "conv_frontend.onnx")`; `RunOptions.parse` defaults `language` to `.auto` and `threads` to 4; `hint(for: uk entry, mode: .manifest) == nil`; `hint(for: de entry, mode: .manifest) == "German"`; `hint(for: de entry, mode: .fixed("en")) == "English"`.
- [ ] **Step 2: run, expect failures. Step 3: implement `ModelVerifier`, `RunOptions`, `EvalEngine`, `Run`, `main.swift`. Step 4: `swift test` passes; `swift run -c release qwen-runner --set <smoke> --out /tmp/x.jsonl --model 0.6b` is exercised in Task 6.**

---

### Task 5: Scorer

**Files:**
- Create: `tools/transcription-eval/score.py`, `tools/transcription-eval/test_score.py`

**Interfaces:**
- `normalize(text: str, lang: str) -> list[str]` (NFKC, casefold, drop `P*`/`S*`, tokens; characters for `zh`/`ja`/`th`).
- `edit_distance(a: list, b: list) -> int`.
- `score_clip(ref: str, hyp: str, lang: str) -> tuple[int, int]` → (errors, reference tokens).
- `load_run(path) -> tuple[dict, dict[str, dict]]` → (header, clips by id; clips with `error` kept with `hyp=None`).
- `summarize(clips) -> dict[str, Row]` keyed by language and `"all"`, `Row(clips, errors, tokens, mean_clip_rate, no_speech)`.
- `compare(a, b, seed=1, resamples=1000) -> dict[str, (delta, lo, hi)]`; raises `SystemExit(2)` with the id difference when the sets differ.
- `main(argv)` prints the markdown table; `--worst N`.

- [ ] **Step 1: Tests** (`unittest`): `normalize("Willst du mit zu Rewe kommen?", "de") == ["willst","du","mit","zu","rewe","kommen"]`; `normalize("你好，世界", "zh") == ["你","好","世","界"]`; `edit_distance(list("kitten"), list("sitting")) == 3`; `score_clip("", "", "de") == (0, 0)`; `score_clip("", "hallo welt", "de") == (2, 0)`; `summarize` of two clips (2/6 and 0/4) gives `all` errors 2 tokens 10 mean 1/6; `compare(run, run)` gives `(0.0, 0.0, 0.0)` for every key; `compare` with an extra id exits 2.
- [ ] **Step 2: `python3 -m unittest test_score` fails (ImportError). Step 3: implement. Step 4: passes.**

---

### Task 6: Smoke set, end-to-end run, README, docs

**Files:**
- Create: `tools/transcription-eval/smoke_set.py`, `tools/transcription-eval/README.md`
- Modify: `docs/transcription-plan.md` (T0.1 decided), `docs/architecture.md` (one pointer line in Voice transcription)

- [ ] **Step 1:** `smoke_set.py --out <dir>` writes the clips of the spec with `say -v <voice> -o <id>.aiff "<text>"` and `manifest.json` (reference = the sentence; `""` for the silent clip made with `say -o silence.aiff "[[slnc 3000]]"`).
- [ ] **Step 2:** Build the smoke set, run `qwen-runner --model 0.6b --language auto` and `--language manifest`, score both and compare; expected: the WER of the sentences is low (TTS), the 45 s passage has `stretches >= 2`, the silent clip has `hyp ""`, the self-comparison shows Δ 0.
- [ ] **Step 3:** README: setup (home layout, how the files were verified), building Niklas's set (Voice Memos, AirDrop, manifest rules for numbers and names), run and score commands, the parity check on three phone notes, the workflow for options A to D.
- [ ] **Step 4:** docs lines; `git status` shows only the intended files; report the evidence.
