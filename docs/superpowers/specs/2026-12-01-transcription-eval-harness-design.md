# Transcription evaluation harness (Option F)

**Status:** designed 2026-12-01 on branch `feature/transcription-eval`, after Niklas chose options A, B,
C, D and F of the quality plan on 2026-12-01 (iOS first, one option at a time). This is F, built
first because every later option is judged by its numbers. Plan:
`docs/superpowers/plans/2026-12-01-transcription-eval-harness.md`.
**Scope:** the Mac only. The iOS app changes in one place (a constants file the harness shares).
Android and web are out; they can join the runner later through the same manifest and JSONL.

## Intent

The transcripts Qwen3-ASR 0.6B writes for Niklas's voice notes are still poor, and nothing in the
project can say by how much, or whether a change helps. `docs/transcription-plan.md` phase 0 asked for
a harness on 2026-10-06 and it was never built; the 2026-11-30 report called it the critical path.
This harness turns "quality is low" into a word error rate per language on Niklas's own notes, and
turns each of options A to D into a before-and-after number, measured on the Mac in seconds instead
of on the phone in an afternoon.

## Goals

- Run the app's exact Qwen3-ASR decode pipeline on a folder of voice notes on the Mac: the same
  VAD windows, speech packing, 20 s cap, language option, output cleaning and joining as
  `SherpaQwenEngine` on iOS, with the same model files.
- Score the result against reference texts: word error rate (character error rate for Chinese,
  Japanese and Thai) per clip, per language and overall.
- Compare two runs clip by clip, with a paired bootstrap confidence interval, so a 1 % change on
  25 clips is not mistaken for progress.
- Run the 0.6B or the 1.7B, told the clip's language or left to detect, so options A and B have
  numbers before any app code is written.
- Keep every voice note and every transcript outside the repository.

## Non-goals

- Downloading corpora (FLEURS, Common Voice). The set is Niklas's own notes; a public corpus can be
  added later through the same manifest.
- Speed or memory measurement on the phone. The runner records decode time on the Mac only as a
  sanity figure.
- A runner for Android or web.
- Replacing the Developer screen's test models on the phone.

## Anti-goals

- A voice note, a reference text or a hypothesis committed to git, or written anywhere under the
  repository.
- A second copy of the engine's tuning constants that can drift from the app's.
- A download the harness makes on its own. Models come from the pinned catalogue the app already
  trusts; the files are verified by SHA-256 against `QwenModelCatalog` before use.

## Constraints

- macOS, Apple silicon, Xcode 27.2 (Swift 6.4), system Python 3.9.6 with no third-party packages.
- sherpa-onnx 2.0.3 with ONNX Runtime 1.28.2, the same versions the app vendors. The macOS shared
  build (`libsherpa-onnx-c-api.dylib`, `libonnxruntime.dylib`) and the C header are identical in
  API to the iOS framework; the header bytes were compared and match.
- Model files: the 0.6B (987,015,347 bytes) and 1.7B (2,404,222,421 bytes) int8 exports and Silero
  VAD v4, exactly the files of `QwenModelCatalog`. On 2026-12-01 they were recovered from the
  2026-11-30 spike's scratchpad, every SHA-256 re-checked against the catalogue, and copied to
  `~/Library/Application Support/shroud-transcription-eval/`.
- Project rules: no deprecated APIs, `// Human:` / `// Agent:` comments on Swift, commits only on
  Niklas's request with `TASK:`/`CHORE:`/`DOCS:` prefixes, no AI attribution.

## Approaches considered

1. **Python with the `sherpa-onnx` wheel.** PyPI has a cp39 macOS arm64 wheel for 2.0.3. Quick, but
   the VAD windowing, packing, splitting and output cleaning would be rewritten in Python and could
   silently differ from the Swift; and options C and D change exactly that Swift.
2. **The sherpa-onnx command-line tools.** `sherpa-onnx-offline` has no language flag for Qwen3-ASR
   and no packing; `sherpa-onnx-vad-with-offline-asr` decodes each VAD segment alone. Neither is the
   app's pipeline.
3. **A SwiftPM command-line tool that compiles the app's own pure Swift files.** `QwenSegments`,
   `QwenTranscriptJoin`, `QwenOutput` and `QwenLanguage` import only Foundation and are linked in by
   symlink, as the vendored `SherpaOnnx.swift` wrapper is. A new `QwenDecodeSettings` file holds the
   engine's constants and is shared the same way. Only the actor shell of the engine (model store,
   memory checks, gates) is not shared; its decode loop is mirrored in about 100 lines.

Chosen: 3 for the runner, with a Python scorer (plain text in, numbers out, where Python's
`unicodedata` and `unittest` are enough and nothing from sherpa-onnx is needed).

## Design

### Where it lives

`tools/transcription-eval/`, the location `docs/transcription-plan.md` T0.1 proposed. (The project
layout convention lists `scripts/` for one-file generators; a package with its own build and tests
is a tool, and the earlier plan already named the folder.) Contents:

| Path | Role |
| ---- | ---- |
| `README.md` | Setup, how to build the set, run, score, and what the numbers mean |
| `QwenRunner/` | SwiftPM package: `qwen-runner` executable |
| `score.py`, `test_score.py` | Scorer and its unit tests (Python 3.9 stdlib) |
| `smoke_set.py` | Builds a text-to-speech set with `say` for a pipeline self-test |

Everything the harness reads and writes at run time is under one home directory,
`$SHROUD_EVAL_HOME`, default `~/Library/Application Support/shroud-transcription-eval/`:

| Path under the home | Content |
| ------------------- | ------- |
| `lib/sherpa-onnx-v2.0.3-osx-arm64-shared/` | The macOS release: `lib/*.dylib`, `include/`, `bin/` |
| `models/qwen3-0.6b/`, `models/qwen3-1.7b/` | The catalogue files, same layout as on the phone |
| `vad/silero_vad.onnx` | Silero VAD v4 |
| `sets/<name>/manifest.json` and audio | An evaluation set (Niklas's notes, or the smoke set) |
| `runs/<name>.jsonl` | One run's output |

### Manifest

`manifest.json` is a JSON array; each entry is one clip:

```json
{"id": "de-012", "file": "de/012.m4a", "lang": "de", "ref": "Willst du mit zu Rewe kommen?"}
```

`file` is relative to the manifest's folder and may be any container Core Audio reads (`.m4a` as
the app records, `.wav`, `.aiff`, `.caf`). `lang` is the ISO 639-1 code the app's picker uses
(`nb` for Norwegian Bokmål). `ref` is what was said, written as the speaker would write it;
`""` for a clip with no speech. Ids are unique within a set and stable, so runs on the same set
compare clip by clip.

### Runner

```
cd tools/transcription-eval/QwenRunner
swift run -c release qwen-runner --set <dir> --out <file.jsonl> --model 0.6b|1.7b \
    [--language auto|manifest|<code>] [--threads 4]
```

- `--language auto` (default) tells the model nothing: today's "Automatic" on the phone.
  `manifest` tells it each clip's `lang` when Qwen3-ASR supports it (the pin case; an unsupported
  language such as `uk` is recorded as `detect` and told nothing). A fixed `<code>` tells every
  clip that language.
- Before loading, the runner checks every model file's size and SHA-256 against
  `QwenModelCatalog` (symlinked in). A mismatch names the file and stops.
- Audio is read with `AVAudioFile` and converted to 16 kHz mono Float32 by `AVAudioConverter`
  (band-limited, as `TranscriptionPCM.mono16k` on iOS).
- The decode is the engine's: the VAD fed one `vadWindowSize` window at a time, `flush`, segments
  collected as absolute sample ranges, `QwenSegments.pack` to `maxSegmentSeconds`,
  `QwenSegments.split` for an over-long segment, one stream per piece with the `language` option,
  `QwenOutput.text`, `QwenTranscriptJoin.join`. Every constant comes from `QwenDecodeSettings`.
- One JSON line per clip, in manifest order:

```json
{"id":"de-012","lang":"de","ref":"…","hyp":"…","hint":"German","model":"qwen3-0.6b",
 "seconds":4.8,"decode_seconds":1.1,"rtf":0.23,"stretches":1,"pieces":1}
```

  `hint` is the name told to the model or `"detect"`. A clip whose file cannot be read gets
  `{"id":…,"error":"unreadable"}` and the run continues; the exit code is 1 at the end if any clip
  failed. The run's settings (`model`, `language` mode, `threads`, `settings` as the
  `QwenDecodeSettings` values) are written once as the first line, `{"run": {…}}`, so a result
  file says how it was made.
- Progress goes to stderr (`de-012 4.8 s → 1.1 s`); nothing of the text is printed unless
  `--print` is given.

### Shared app code

The runner compiles these app files by relative symlink, so a change in the app is a change in the
harness and the harness fails to build the moment the app's names change:

| Symlink target | Why |
| -------------- | --- |
| `ios/shroud/Services/Transcription/QwenSegments.swift` | pack and split |
| `ios/shroud/Services/Transcription/QwenTranscriptJoin.swift` | join |
| `ios/shroud/Services/Transcription/QwenOutput.swift` | header stripping |
| `ios/shroud/Services/Transcription/QwenLanguage.swift` | ISO code to model name |
| `ios/shroud/Services/Transcription/QwenModelCatalog.swift` | pinned sizes and hashes |
| `ios/shroud/Services/Transcription/QwenDecodeSettings.swift` | **new**, the engine's constants |
| `ios/Vendor/SherpaOnnx/SherpaOnnx.swift` | the config builders and wrapper classes |
| `ios/Vendor/SherpaOnnx/iphoneos/SherpaOnnxC.framework/Headers/sherpa-onnx/c-api/c-api.h` | the C API |

`QwenModelCatalog.swift` names `TranscriptionModelID`, which lives in `TranscriptionTypes.swift`
with app-wide types. The runner therefore does not symlink that file; it declares the two cases it
needs in a small `TranscriptionModelID` of its own with the same raw values (`qwen3-0.6b`,
`qwen3-1.7b`) and the same `family`, so the catalogue compiles unchanged. A test in the runner
pins the two raw values to the app's.

`QwenDecodeSettings` (new, in the app) holds, with today's values and the engine's doc comments
moved over: `maxSegmentSeconds` 20, `vadMaxSpeechSeconds` 15, `minSilenceSeconds` 0.5,
`minSpeechSeconds` 0.25, `vadThreshold` 0.5, `vadWindowSize` 512, `threads` 4, `maxNewTokens` 256,
`maxTotalLen` 512, `temperature` 1e-6, `topP` 0.8, `seed` 42, `hotwords` "", `decodingMethod`
"greedy_search", `maxActivePaths` 4, `featureDim` 80, `sampleRate` 16000, `languageOption`
"language", `vadBufferSeconds` 60. `SherpaQwenEngine` keeps its public static names as forwards
(`QwenLoadTest` and the tests use them) and reads the settings everywhere else. Behaviour does not
change; the existing engine tests prove it. Android's constants stay where they are (the runner is
iOS-first, like the rest of this work); the file's comment names the Kotlin twins.

### Scorer

```
python3 tools/transcription-eval/score.py <run.jsonl> [<other.jsonl>] [--by-language] [--worst N] [--seed 1]
```

- Normalisation before scoring, the same for reference and hypothesis: Unicode NFKC, case folded,
  every character in a Unicode punctuation or symbol category (`P*`, `S*`) removed, whitespace
  collapsed. Numbers are not spelled out: a reference written "20" against a hypothesis "zwanzig"
  counts as an error, and the README tells the writer of references to write numbers the way they
  expect the model to.
- Word error rate per clip: Levenshtein distance over whitespace tokens divided by reference tokens.
  For `zh`, `ja` and `th` the tokens are characters with spaces removed (a character error rate).
  A clip with an empty reference and an empty hypothesis has 0 errors over 0 tokens; with an empty
  reference and text in the hypothesis, every hypothesis token is an insertion.
- Per-language and overall rates are token-weighted: total errors over total reference tokens.
  The table also shows the clip count, the mean per-clip rate and the number of clips with no
  speech found (empty hypothesis against a non-empty reference), since that is the pocket-recording
  and VAD failure mode.
- With two runs: the sets must hold the same ids (otherwise the scorer names the missing ids and
  exits 2). The table gains a Δ column and a 95 % confidence interval from a paired bootstrap over
  clips (1000 resamples of the per-clip error and token counts, seed 1), marked `*` when the
  interval excludes zero. A run compared with itself shows Δ 0 and the interval [0, 0].
- `--worst N` prints the N clips with the most errors as reference and hypothesis lines, so the
  errors can be read. That is the only place note text appears, and only on the terminal.
- Exit code 0 on success, 2 on a usage or input error.

### Smoke set

`python3 tools/transcription-eval/smoke_set.py --out "$SHROUD_EVAL_HOME/sets/smoke"` writes a set
from macOS `say`: eight short sentences each in German (Anna), English (Samantha), French
(Thomas), Spanish (Mónica) and Italian (Alice), one German passage of about 45 s (two packed
stretches), and one silent clip with an empty reference. It exists to prove the pipeline (the
runner reads AIFF, finds speech, packs, decodes, the scorer reads the JSONL and shows a low rate
and 0 for the self-comparison), not to measure the model: text-to-speech is not a voice note.

### Niklas's set

The README describes it: record the notes with the iPhone's Voice Memos app (AAC `.m4a` at 44.1 kHz,
like Shroud's own notes), one note per clip, in the languages he uses, 20 to 30 clips, some with
background noise, names and numbers; AirDrop the folder to the Mac; write `manifest.json` with the
reference text per clip. A Shroud voice note itself can also be used when it is exported from the
app's share sheet as a file. The set lives under the harness home, never in the repository.

### Workflow for options A to D

1. Build the set once; run `--model 0.6b --language auto` → `runs/baseline-06b-auto.jsonl`.
2. For A: run `--language manifest` (the best case of a correct language decision) and compare.
   The app-side decision rule is then built and measured in a later plan.
3. For B: run `--model 1.7b` in both language modes and compare.
4. For C and D: the change lands in the shared pure files; `swift build` picks it up; run and
   compare against the baseline.
5. Any change that is kept writes its two run names and the score table into that option's spec.

## Risks and unknowns

- **SwiftPM and symlinked sources.** SwiftPM follows file symlinks in `Sources/`; if a toolchain
  does not, the fallback is a tiny `link.sh` that copies the files before `swift build`. Decided at
  Task 2 by building.
- **Runtime parity with the phone.** The decode loop is mirrored, not shared. The README asks for
  a parity check: three notes transcribed on the phone (Developer screen, same model, same
  language mode) must match the runner's `hyp` exactly. If they do not, the runner is wrong and is
  fixed first.
- **The 1.7B on this Mac** needs about 3.4 GB; the machine ran it on 2026-11-30.
- **Text-to-speech clips** can decode unrealistically well. The smoke set is a self-test only.
- **References in the writer's spelling** (numbers, names, "ß") decide errors as much as the model
  does; the README gives rules.
