# Transcription evaluation harness

Measures the word error rate of the app's Qwen3-ASR voice-note transcription on the Mac, on your own
voice notes, and compares two runs clip by clip. It exists so that every change to the engine's
tuning (`ios/shroud/Services/Transcription/QwenDecodeSettings.swift`) or to its pure helpers
(`QwenSegments`, `QwenOutput`, `QwenTranscriptJoin`, `QwenLanguage`) has a before-and-after number
before it reaches a phone. Design: `docs/superpowers/specs/2026-12-01-transcription-eval-harness-design.md`.

| Piece | What it does |
| ----- | ------------ |
| `QwenRunner/` | SwiftPM tool `qwen-runner`: decodes a folder of clips exactly as `SherpaQwenEngine` does on iOS. It compiles the app's own Swift files by symlink (`QwenRunner/Sources/QwenRunnerKit/Shared/`). |
| `score.py` | Scores a run (WER per language, CER for zh/ja/th) and compares two runs with a paired bootstrap. Python 3.9, standard library only. |
| `smoke_set.py` | Builds a text-to-speech set with `say` to prove the pipeline end to end. |
| `reading_set.py` | Writes the manifest and reading sheet for your own 25-clip set, so only recording is left. |
| `test_score.py` | Unit tests for the scorer: `python3 -m unittest -v test_score`. |

Nothing the harness reads or writes at run time lives in the repository.

## The home folder

Everything sits under `$SHROUD_EVAL_HOME`, by default
`~/Library/Application Support/shroud-transcription-eval/`:

| Path | Content |
| ---- | ------- |
| `lib/sherpa-onnx-v2.0.3-osx-arm64-shared/` | The sherpa-onnx 2.0.3 macOS release (`lib/libsherpa-onnx-c-api.dylib`, `lib/libonnxruntime.dylib`, `include/`, `bin/`), from `https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.3`. Same version the app vendors; the C header is byte-identical to the app's. |
| `models/qwen3-0.6b/`, `models/qwen3-1.7b/` | The model files in the app's layout (`conv_frontend.onnx`, `encoder.int8.onnx`, `decoder.int8.onnx`, `tokenizer/`). |
| `vad/silero_vad.onnx` | Silero VAD v4. |
| `sets/<name>/` | An evaluation set: audio files and `manifest.json`. |
| `runs/<name>.jsonl` | A run's output. |

The runner refuses to load a model whose files do not match `QwenModelCatalog` (size and SHA-256),
so the models must be exactly the pinned files the phones download. On 2026-12-01 the home was filled
from the 2026-11-30 spike's downloads after every hash was re-checked; to fill it again, download
the files of the catalogue's repositories at the pinned revisions and check them with `shasum -a 256`.

## A set of your own notes

The quick way: `python3 reading_set.py --out "$SHROUD_EVAL_HOME/sets/mine"` writes a `manifest.json`
with 25 clips whose references are already known (10 German and 8 English sentences with names,
times and numbers, three passages longer than 20 s, four free slots) and `READ_ALOUD.md`, the sheet
to record from. Record each line as one Voice Memo named after its id, AirDrop the `.m4a` files
into the set folder, speak the four free slots as real notes and type what you said into their
`ref`. Running the script again keeps the refs you typed and lists the files still missing.

The general way, for notes you already have:

1. Record 20 to 30 notes with the iPhone's Voice Memos app (AAC `.m4a` at 44.1 kHz, as Shroud
   records), one note per clip, in the languages you use, some with background noise, names and
   numbers, a few longer than 20 s. A Shroud voice note exported from the share sheet as a file works
   too.
2. AirDrop the folder to the Mac into `sets/<name>/`.
3. Write `sets/<name>/manifest.json`, a JSON array with one entry per clip:

```json
[
  {"id": "de-01", "file": "de-01.m4a", "lang": "de", "ref": "Willst du mit zu Rewe kommen?"},
  {"id": "en-01", "file": "en-01.m4a", "lang": "en", "ref": "Could you bring the book tomorrow?"}
]
```

`id` is unique and stable (runs are compared by it). `file` is relative to the manifest. `lang` is
the app's ISO 639-1 code (`nb` for Norwegian Bokmål). `ref` is what was said, in the spelling you
expect the model to produce: write numbers as digits when you would expect digits ("um 20 Uhr"),
names as they are spelled, and leave out filler sounds. Punctuation and case do not matter; the
scorer removes them. A clip with no speech has `"ref": ""`.

## Running

```bash
export SHROUD_EVAL_HOME="$HOME/Library/Application Support/shroud-transcription-eval"
cd tools/transcription-eval/QwenRunner
swift build -c release
.build/release/qwen-runner --set "$SHROUD_EVAL_HOME/sets/mine" --out "$SHROUD_EVAL_HOME/runs/baseline-06b-auto.jsonl" --model 0.6b
```

| Flag | Meaning |
| ---- | ------- |
| `--model 0.6b` or `1.7b` | Which model. The 1.7B needs about 3.4 GB of memory. |
| `--language auto` (default) | The model is told nothing: the phone's "Automatic". |
| `--language manifest` | Each clip's `lang` is told to the model when Qwen3-ASR has it (the pin case). A language it lacks (`uk`, `he`, `nb`, `ca`, `hr`) is recorded as `detect`. |
| `--language de` | Every clip is told that language. |
| `--threads N` | sherpa-onnx threads (default 4, the app's). |
| `--print` | Also print each transcript to the terminal. |

Progress goes to stderr; transcripts go only into the run file. A clip Core Audio cannot read is
recorded as `{"id":…,"error":"unreadable"}`, the run continues, and the exit code is 1 at the end.
The first line of the run file, `{"run": {…}}`, records the model, the language mode, the thread
count and every numeric `QwenDecodeSettings` value.

## Scoring

```bash
cd tools/transcription-eval
python3 score.py "$SHROUD_EVAL_HOME/runs/baseline-06b-auto.jsonl"
python3 score.py "$SHROUD_EVAL_HOME/runs/baseline-06b-auto.jsonl" "$SHROUD_EVAL_HOME/runs/change.jsonl"
python3 score.py "$SHROUD_EVAL_HOME/runs/change.jsonl" --worst 5
```

- **WER** is token weighted: total errors over total reference tokens, per language and overall.
  Reference and hypothesis are normalised the same way first (Unicode NFKC, case folded,
  punctuation and symbols removed). Chinese, Japanese and Thai are scored on characters.
- **mean/clip** is the mean of the per-clip rates, which weighs short notes as much as long ones.
- **no speech** counts clips with an empty hypothesis against a non-empty reference: the VAD or the
  model found nothing. **failed** counts unreadable clips (every reference token is an error).
- With two runs the table gains **Δ** (second minus first) and a **95 % interval** from a paired
  bootstrap over clips (1000 resamples, seed 1). `*` marks an interval that excludes zero: only then
  is a change more than noise on this set. A run compared with itself shows Δ 0 and [0, 0].
- `--worst N` prints the N clips with the most errors as reference and hypothesis lines. That is the
  only place note text appears outside the run file.

## Smoke set

```bash
python3 smoke_set.py --out "$SHROUD_EVAL_HOME/sets/smoke"
```

Forty-two `say` clips: eight sentences each in de, en, fr, es and it, a German passage of about
37 s (so the runner packs more than one 20 s stretch), and three seconds of silence with an empty
reference. Run and score it to prove the pipeline works; text-to-speech says nothing about the model
on real notes.

## Parity with the phone

The runner mirrors the engine's decode loop rather than sharing it (the engine is an actor bound to
the app). Whenever `EvalEngine.swift` or `SherpaQwenEngine.swift` changes, check three notes: the
transcript the phone writes (Developer screen, same model, "Tell the model the language" matching
the language mode) must equal the runner's `hyp` for the same file. If they differ, the runner is
wrong and is fixed first.

## Using it for a change

1. Run the baseline once on your set: `--model 0.6b --language auto`.
2. Make the change in the app's files; `swift build -c release` picks it up through the symlinks.
3. Run again with a new `--out` name and compare the two runs.
4. Keep the change only when Δ is negative and the interval excludes zero (or when the change is
   about something the rate does not show, and you say so). Record the two run names and the table
   in the change's spec.

## Tests

```bash
cd tools/transcription-eval/QwenRunner && swift test
cd tools/transcription-eval && python3 -m unittest -v test_score
```
