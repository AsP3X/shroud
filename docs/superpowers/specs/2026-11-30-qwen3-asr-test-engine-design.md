# Qwen3-ASR as a test transcription engine (iOS and Android)

**Status:** approved by Niklas 2026-11-30. Plan:
`docs/superpowers/plans/2026-11-30-qwen3-asr-test-engine.md`.
**Scope:** iOS/iPad and Android. Web is out.

## Intent

Niklas wants to judge Qwen3-ASR against Whisper on real voice notes, on his own iPhone and Android
phone, before deciding whether it has a future in Shroud. The 2026-11-30 research
(`reports/Voice note transcription approaches.md`) found no phone measurements for Qwen3-ASR at
all, and only vendor accuracy numbers. He accepts that Qwen3-ASR lacks Ukrainian, Hebrew, Norwegian
Bokmål, Catalan and Croatian.

This adds Qwen3-ASR **next to** Whisper as a test tool. It does not change how Shroud transcribes
for anyone.

## Goals

- Run Qwen3-ASR 0.6B and 1.7B on-device on an iPhone and an Android phone, on any voice note in any
  chat, sent or received.
- See the Qwen transcript beside the normal (Whisper or peer-supplied) transcript of the same note.
- See, for every test run: model, audio length, decode time, real-time factor and peak memory.
- The same model files on both platforms, so results are comparable.

## Non-goals

- Web client.
- Replacing Whisper, or letting a test model produce the note's real transcript.
- A batch benchmark over many notes, or scoring against reference text. That is the evaluation
  harness (transcription plan T0.x).
- Timestamps, hint words, live-call captions.
- Supporting the five languages Qwen3-ASR lacks.

## Anti-goals

These would make the work a failure even if it runs:

- A test transcript leaves the device, is shared with a chat peer or another device, is written to
  the message store, or teaches the per-chat language history.
- Normal transcription gives a different result, fails, or is cut short because this exists. (In a
  debug build it may wait for a running test decode to finish; see "One model in memory".)
- The test engine or its library reaches users in a release build.
- Decrypted audio or transcript text is written to a temp file or a log.

## Constraints

- Audio and text stay on the device; only model weights are downloaded (plan rule R3,
  `.cursor/rules/security-crypto.mdc`).
- Every downloaded file is pinned by revision, size and SHA-256 and checked before use, as
  `WhisperModelStore` does on Android.
- No deprecated APIs. Inline `// Human:` / `// Agent:` comments on the engine, download and storage
  code (`.cursor/rules/inline-documentation.mdc`).
- Work in a worktree based on an up-to-date `dev`. The main checkout currently holds uncommitted
  voice-take work in `VoiceMessageBubble.swift` and `VoiceBubble.kt`, which this change also
  touches; expect a merge there.
- Android's native build region in `app/build.gradle.kts` (lines 146–176) is not edited.
  `settings.gradle.kts` allows only `google` and `mavenCentral` (`FAIL_ON_PROJECT_REPOS`).

## Approaches

| | Approach | Trade-off |
| - | -------- | --------- |
| **A (chosen)** | sherpa-onnx on both phones, same int8 ONNX files | Comparable across platforms, one integration. CPU only. The 1.7B (2.4 GB) may not load on phones with little memory. |
| B | speech-swift (MLX, GPU) on iPhone, sherpa-onnx on Android | Faster and smaller on iPhone (1.7B at 1.6 GB), but the two phones run differently compressed models, and it is two integrations. |
| C | A Mac command-line comparison only | Cheapest, but says nothing about phone speed or memory. |

Niklas asked for a recommendation and took A: for a test, comparable results matter more than
iPhone speed. If the 1.7B will not load on the iPhone, B's iPhone half can be added later as one
more engine behind the same switch.

## What Niklas decided

- Add Qwen3-ASR additionally, for testing; Whisper stays.
- iPhone and Android.
- The five missing languages are acceptable.
- Approach A.

Everything below is a design call made for him, marked **(call)** where he might disagree.

## Design

### What he sees

**Settings › Developer** (new row, debug builds only) opens one screen:

```
Developer
─────────────────────────────────────────
Test transcription model
  ( ) Off
  (•) Qwen3-ASR 0.6B        0.99 GB   Installed
  ( ) Qwen3-ASR 1.7B        2.4 GB    Download
      Unofficial build. May not load on this phone.

  [ Delete downloaded test models ]
```

Picking a model that is not installed starts its download, with a progress bar and Cancel.

With a test model picked, every voice bubble's long-press menu gains **Transcribe with test
model**. The result appears in its own panel under the bubble, below the normal transcript drawer:

```
┌ Test · Qwen3-ASR 0.6B ───────────────────────┐
│ Kannst du mir bitte morgen das Buch          │
│ mitbringen?                                  │
│ 12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB     │
│                                     [ Copy ] │
└──────────────────────────────────────────────┘
```

While it runs the panel shows "Transcribing…" (and "Loading model…" on the first run). A failure
shows its sentence in the panel. The panel is held in memory only: it is gone when the chat is
left, and the menu item runs it again.

### Separation from normal transcription (call)

The test engine never becomes the app's engine. `TranscriptionSession.shared` (iOS) and
`TranscriptionModule.session` (Android) keep Whisper and are not touched. The test path gets its
own `TranscriptionSession` instance holding the Qwen engine, its own small coordinator
(`TestTranscription`), and its own result type. It does not call `shareTranscript`,
`applyOwnVoiceTranscript`, `AnnotationSender`, `LocalMessageStore` or `TranscriptionLanguageMemory`.

Why: a test model that could replace the real transcript would be shared with the peer under
"first transcript wins" and persisted. Keeping the two paths apart makes the anti-goals hold by
construction, and it gives the side-by-side view for free.

The existing session classes need one small change to allow a second instance: the pref key the
selected model is read from becomes a constructor parameter (default `transcription.model`), so
the test instance reads `transcription.test.model`.

### One model in memory (call)

Whisper and Qwen must not be loaded together; on an iPhone that is the likeliest way to get the
app killed. A debug-only arbiter (`TranscriptionModelSlot`) owns that rule in both directions:

- **A test run starts:** it waits for any normal decode in progress to finish. It never aborts one
  (Android `WhisperCppEngine.release()` aborts a run, so it is called only when Whisper is idle).
  Then Whisper's model is released and Qwen loads. iOS needs a release hook added to
  `WhisperKitEngine`.
- **Normal transcription needs Whisper while Qwen is loaded:** it waits for a running test decode
  to finish, Qwen's model is released, then Whisper loads as usual.
- Qwen's model is also released when the test model is switched off, on memory warnings /
  `onTrimMemory`, and on app lock.

The hook in the normal path is one call before the Whisper engine loads its model. In a release
build the arbiter does not exist and that call compiles to nothing, so release behaviour is
byte-for-byte today's. The arbiter gets its own unit tests (both directions, no abort of a running
decode, no deadlock when both are requested at once).

### Engine

A new `SherpaQwenEngine` on each client implements the existing `TranscriptionEngine` interface
(`id = "sherpa-qwen3"`).

- **Model identity:** the existing `TranscriptionModelID` / `TranscriptionModelId` enums gain
  `qwen3_0_6b` and `qwen3_1_7b`. They are never offered in Settings › Transcription and never
  written to `transcription.model`; the test choice lives in its own pref
  (`transcription.test.model`). The Whisper engines answer `modelUnavailable` for them.
- **Audio in:** the same decoded 16 kHz mono PCM the Whisper path uses (iOS
  `InMemoryAudioDecoder`, Android `AudioPcmDecoder`). No temp file.
- **Long notes:** Qwen3-ASR takes a bounded input (`maxTotalLen = 512` tokens), so the engine cuts
  the note with sherpa-onnx's Silero VAD into speech segments of at most 20 s, decodes each, and
  joins the texts with a space. The same segmenter runs on both platforms. iOS `VoiceActivity`
  trimming is not applied on this path.
- **Language:** when the user's pinned transcription language (the global pin,
  `TranscriptionLanguage.pinnedLanguage`) is one Qwen3-ASR supports, it is passed as the
  per-stream `language` option (English name, e.g. `German`). Otherwise the model detects per
  segment. A pinned language Qwen lacks is treated as "detect". sherpa-onnx does not return the
  detected language, so `TranscriptionOutput.language` is the pin or nil and
  `languageProbability` is nil.
- **Text cleaning:** the existing `VoiceTranscript.cleaned` / Android `cleaned`, so both engines'
  output is judged after the same cleanup.
- **Threads:** one decode at a time on a dedicated thread; sherpa `numThreads` 4 (call; shown in
  the panel if it varies).
- **Metrics:** decode time is wall-clock around segmentation plus decoding, excluding model load;
  RTF = decode time ÷ audio seconds. Peak memory: Android `VmHWM` (as `TranscriptionBenchmark`
  reads it), iOS `task_vm_info.phys_footprint` sampled during the run.

### Models and downloads

| Model | Source (Hugging Face) | Size on device | Standing |
| ----- | --------------------- | -------------- | -------- |
| Qwen3-ASR 0.6B int8 | `csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25` | about 0.99 GB | Official sherpa-onnx package |
| Qwen3-ASR 1.7B int8 | `thieunv-asilla/sherpa-onnx-qwen3-asr-1.7B-int8` | about 2.4 GB | Unofficial, untested here |
| Silero VAD | sherpa-onnx `silero_vad.onnx` | about 2 MB | Official |

- Each model is several files (`conv_frontend.onnx`, `encoder.int8.onnx`, `decoder.int8.onnx`,
  `tokenizer/…`). The catalogue pins a commit revision and, per file, size and SHA-256. The values
  are taken at implementation time and recorded in this document, the way plan T3.6 records the web
  pins.
- **Android:** a `QwenModelStore` in `noBackupFilesDir/qwen3-asr`, not in `whisper/`
  (`WhisperModelStore.pruneUnknownFiles()` would delete the files). It reuses the resumable,
  verified download logic; the builder extracts that from `WhisperModelStore` into a shared helper
  rather than copying it.
- **iOS:** there is no pinned downloader today (WhisperKit downloads its own files), so this adds
  one: `URLSession` download to `Application Support/qwen3-asr`, excluded from backup, free-space
  check, size and SHA-256 check before the file is moved into place.
- Downloads go only to `huggingface.co` and its file CDN, the hosts the Whisper downloads already
  use.
- The directories go on both wipe keep-lists beside the Whisper directory (public weights, kept
  across Log Out), and "Delete downloaded test models" removes them.
- If the 1.7B fails its smoke test on both phones during implementation, it is dropped from the
  catalogue and the result is recorded here (call).

### The library

sherpa-onnx v2.0.3 (Apache-2.0) with its ONNX Runtime (MIT).

**Where these facts come from.** They were read on 2026-11-30 from GitHub and Hugging Face file
listings and sherpa-onnx source, not from a build: v2.0.3 is the current release (2026-11-22);
Qwen3-ASR support arrived in v1.12.34 and the language option in v1.12.36; the repository root has
a `Package.swift` (iOS 15+) with a binary target `sherpa-onnx-v2.0.3-ios-static.xcframework.zip`
and onnxruntime 1.28.2 from `csukuangfj/onnxruntime-libs`; Kotlin has
`OfflineQwen3AsrModelConfig` and `OfflineStream.setOption`; the config fields are `convFrontend`,
`encoder`, `decoder`, `tokenizer`, `maxTotalLen = 512`, `maxNewTokens = 128`. The official 0.6B
package is documented at <https://k2-fsa.github.io/sherpa/onnx/qwen3-asr/pretrained.html>. The
unofficial 1.7B repository was listed, not opened file by file. Nothing here has been compiled or
run.

**So the first task is a verification spike**, before any app code: fetch the library and the
0.6B, confirm each fact above, confirm the 1.7B repository has the same file layout, and run one
clip through sherpa-onnx's own command-line tool on the Mac. It needs Niklas's go-ahead for the
downloads. If the Swift package does not work as listed, the iOS route becomes "vendor the
xcframeworks and wrap the C API"; if the 1.7B layout differs, it is dropped before any catalogue
work.

- **iOS:** the upstream Swift package at exact version 2.0.3 (static xcframework, about 21 MB
  zipped, plus onnxruntime). If the remote binary fetch comes back truncated, as happened with
  WebRTC, vendor the zip under `ios/Vendor/SherpaOnnx/` the way `Vendor/WebRTC` does. All code
  that references it sits under `#if DEBUG`.
  "Not in a release build" on iOS means **(call)**: the package stays a dependency of the app
  target, every reference is under `#if DEBUG`, and the plan includes a check that a Release build's
  binary contains no sherpa-onnx or onnxruntime symbols and embeds no extra framework. The package
  does appear in `Package.resolved` for every build. If the check fails (for example onnxruntime
  turns out to be dynamic), the fallback is per-configuration linking through a vendored local
  package, and that is raised with Niklas before the extra work is done.
- **Android:** upstream ships only an AAR on GitHub releases, and the build allows no extra
  repositories. The AAR is repacked to `arm64-v8a` and `x86_64`, committed under
  `android/vendor/sherpa-onnx/` as a file-based Maven repository declared in
  `settings.gradle.kts`, and documented in a `VENDORED.md` with version, source URL and SHA-256.
  It is a `debugImplementation` dependency, so the release APK does not contain it. Its
  `libc++_shared.so` must agree with the app's (`-DANDROID_STL=c++_shared`); the builder checks
  this and resolves a duplicate with a packaging rule, not by editing the native region.
- Licence entries are added to `ios/shroud/Resources/OpenSourceLicenses.json` and
  `android/app/src/main/assets/licenses/` for sherpa-onnx, ONNX Runtime, Qwen3-ASR (Apache-2.0)
  and Silero VAD (MIT).

### Debug builds only (call)

Neither app has a developer screen today. The Developer row, the menu item, the panel and the
engine exist only in debug builds (`#if DEBUG`, `BuildConfig.DEBUG` and a debug source set on
Android). Reason: this ships an unofficial model source and a new binary library, and a test tool
should not add about 30 MB or a new supply-chain entry to what users install.

Consequence: testing needs a build installed from Xcode or Android Studio. If he needs it in
TestFlight or a release APK, the gate becomes a hidden runtime switch instead and the library ships
to everyone; that is a different decision.

### Design files (call)

`docs/agent-rules/design-sync.md` wants every visible UI change in the `.pen` files. This UI is
debug-only and never reaches users, so the proposal is to leave `iOS-App.pen`, `iPad-App.pen` and
`Android-App.pen` unchanged and say so in the merge summary, which the rule allows for a deliberate
skip. The screens still use the existing design-system components and tokens.

### Tests

- Unit, both clients: segment joining; pinned-language mapping (supported, unsupported, none);
  metrics arithmetic; the catalogue (every file has revision, size, SHA-256); a changed or short
  file fails verification; the Whisper engines refuse Qwen model ids and the Qwen engine refuses
  Whisper ones.
- Isolation, both clients: a test run with a fake engine leaves the message's transcript, the
  outgoing annotation queue and the language history untouched.
- Android device test: transcribe a bundled speech fixture with the 0.6B and assert non-empty text
  (skipped when the model is not installed).
- Manual, on his phones: download each model, transcribe one short and one 2-minute note, in
  German and English, sent and received; check the panel, the numbers, Cancel, Delete, app lock
  during a run, and that the peer's device shows nothing.
- Existing transcription tests on both clients still pass; iOS `xcodebuild test` and Android unit
  tests are run and reported.

## Order of work and hand-offs

Only Niklas has the phones, so the plan has fixed points where he runs something:

1. Verification spike on the Mac (above).
2. Library in each app plus a bare "load the 0.6B and decode one bundled clip" debug action, before
   any UI. **Hand-off:** he runs it on both phones and reports whether it loads, the time and the
   memory.
3. If the 0.6B is killed on the iPhone: try fewer threads; if it still dies, stop and discuss
   approach B's iPhone half. The `increased-memory-limit` entitlement is not assumed, because it
   needs a capability on his developer account.
4. Downloads, developer screen, menu item, panel, arbiter, tests.
5. **Hand-off:** the manual checks under Tests, then the 1.7B on each phone.

## Settled at approval

- **Whisper in the test list (call, proposed with the design and not objected to).** The Developer
  screen's list also offers this phone's Whisper models (iOS base, small, medium; Android base,
  small), so the panel shows Whisper's time and memory on the same note. They run through the same
  coordinator and panel on a second Whisper engine instance with its own engine id
  (`whisperkit-test`, `whispercpp-test`), so its "ready" marker cannot overwrite the normal one.
  The panel line ends with the detected language when the engine reports one.
- **Phones: not answered.** The plan keeps the early load-test hand-off and the iPhone fallback
  step, and does not assume 8 GB.

## Left to the builder

- The exact shape of the shared download helper on Android and the new downloader on iOS.
- Whether sherpa-onnx's Swift wrapper exposes the per-stream `language` option; if not, call the C
  API for it.
- How many seconds of audio fit in `maxTotalLen = 512`, and whether 20 s segments need a lower cap.
- The release hook for `WhisperKitEngine`.
- Where the long-press menu and the panel attach in `VoiceMessageBubble.swift` and `VoiceBubble.kt`
  after the voice-take changes land.

## Risks and unknowns

- No one has published phone speed or memory for Qwen3-ASR. The 0.6B int8 peaked at about 2.3 GB
  resident on a desktop in one report; on an iPhone the system may kill the app instead of
  returning an error, which cannot be caught. The 1.7B is likelier to hit this.
- The 1.7B files come from an individual's repository. They are hash-pinned, but nobody upstream
  vouches for them.
- sherpa-onnx's prebuilt Android libraries may clash with the app's C++ runtime.
- Downloading the library and the models during implementation needs Niklas's go-ahead each time.
