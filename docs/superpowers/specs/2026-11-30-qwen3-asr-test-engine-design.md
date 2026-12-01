# Qwen3-ASR as a test transcription engine (iOS and Android)

**Status:** approved by Niklas 2026-11-30; built on branch `feature/qwen3-asr-test-engine`, awaiting
device testing (see "As built" at the end). Plan:
`docs/superpowers/plans/2026-11-30-qwen3-asr-test-engine.md`.

**Superseded in part on 2026-12-01 (branch `feature/qwen3-asr-default-engine`).** After testing on
his phone, Niklas decided to replace Whisper with Qwen3-ASR on the normal transcription path of
the iOS and Android apps. On that branch the non-goal "Replacing Whisper" and the anti-goals "the
test engine or its library reaches users in a release build" and "a test model produces the note's
real transcript" no longer hold: Qwen3-ASR 0.6B is the app's engine, sherpa-onnx ships in release
builds, and its transcripts are stored and shared like any other. The Developer test feature
described below stays debug-only and still keeps its own results in memory. What the app does now
is described in `docs/architecture.md` (Voice transcription); this document remains the record of
how the test feature was designed and built.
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

## Spike findings

Task 0, run 2026-11-30 on an arm64 Mac (macOS 27.0.1) against the real downloads. Full log:
`.superpowers/sdd/2026-11-30-qwen3-asr-test-engine/task-0-report.md`.

### Facts

| Fact (as stated under "The library") | Result | Evidence |
| ------------------------------------ | ------ | -------- |
| v2.0.3 is the current release (2026-11-22) | Confirmed | GitHub release published 2026-11-22T10:53:37Z, tag commit `38016c6e0622e90bf417c35e8b47e0eb805af417`; `sherpa-onnx-version` reports onnxruntime 1.28.2 |
| Qwen3-ASR arrived in v1.12.34, the language option in v1.12.36 | Confirmed | `CHANGELOG.md` at v2.0.3: 1.12.34 "Add Qwen3-ASR support (#3399)", Kotlin API (#3420); 1.12.36 "Add per-stream language hint for Qwen3-ASR (#3472)" |
| Root `Package.swift`, iOS 15+ | Confirmed | `platforms: [.iOS(.v15), .macOS(.v10_15)]`, swift-tools 5.9 |
| Binary target `sherpa-onnx-v2.0.3-ios-static.xcframework.zip` | Confirmed, one detail differs | Target `SherpaOnnxIOS`. The zip lives under the release tag **`xcframework`**, not `v2.0.3`: `https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v2.0.3-ios-static.xcframework.zip`, checksum `36603efc0908a18a3b4b5ec1a81a15accddbe9948720bf4d931ee14506f42481` (matches the download). 21,010,826 bytes. |
| onnxruntime 1.28.2 from `csukuangfj/onnxruntime-libs` | Confirmed | `.package(url: "https://github.com/csukuangfj/onnxruntime-libs", exact: "1.28.2")`, tag commit `8ebc5ebf92190903c274a7621ba4c96a732335ec`; product `onnxruntime-ios` → binary target `OnnxruntimeIOS`, `onnxruntime-ios-static-xcframework-1.28.2.xcframework.zip` (33,821,118 bytes, checksum `2c2299acbb461d26d4bac4bc85985d40e7c7177ed6072703ae0846d88b0b4599`) |
| onnxruntime for iOS is static | Confirmed (from the manifest; the onnxruntime zip itself was not downloaded) | The static product `sherpa-onnx` depends only on `onnxruntime-ios` (static); the shared variants are a separate product. `SherpaOnnxC.framework/SherpaOnnxC` (ios-arm64) is an `ar` archive (25.9 MB) with 546 undefined `Ort…` references and no onnxruntime inside |
| Swift wrapper for the Qwen3 config | Confirmed | `swift-api-examples/SherpaOnnx.swift:504` `sherpaOnnxOfflineQwen3ASRModelConfig(convFrontend:encoder:decoder:tokenizer:maxTotalLen:maxNewTokens:temperature:topP:seed:hotwords:)` — note the capitals **ASR**; passed as `sherpaOnnxOfflineModelConfig(…, qwen3Asr:)` (line 623) |
| Swift wrapper for the per-stream `language` option | Confirmed — the C API is not needed | `SherpaOnnxOfflineStreamWrapper.setOption(key:value:)` (line 845) over `SherpaOnnxOfflineStreamSetOption` (`c-api.h:1407`). The convenience `SherpaOnnxOfflineRecognizer.decode(samples:)` has no option, so use `createStream()` → `setOption` → `acceptWaveform` → `decode(stream:)` → `getResult(stream:)` |
| Kotlin `OfflineQwen3AsrModelConfig` | Confirmed | `com.k2fsa.sherpa.onnx.OfflineQwen3AsrModelConfig` in the AAR's `classes.jar`; set on `OfflineModelConfig.qwen3Asr` |
| Kotlin `OfflineStream.setOption` | Confirmed | `fun setOption(key: String, value: String)` (`OfflineStream.kt:11`), also `getOption` |
| Config fields `convFrontend`, `encoder`, `decoder`, `tokenizer`, `maxTotalLen = 512`, `maxNewTokens = 128` | Confirmed, plus four more | Also `temperature = 1e-6`, `topP = 0.8`, `seed = 42`, `hotwords = ""` (Kotlin `OfflineRecognizer.kt:79`, Swift line 504) |
| Language value | Confirmed: English name | The decoder prompt is `"language " + value` (`offline-recognizer-qwen3-asr-impl.cc:477`); upstream's Python example says "e.g. Korean, Chinese, English". So `German`, `English`. Not exercised: the CLI has no Qwen3 language flag |
| sherpa-onnx does not return the detected language | Confirmed | CLI output `"lang": ""` on both clips |
| AAR size 52 MB, ABIs | Confirmed | 52,411,426 bytes; `jni/` has `arm64-v8a`, `armeabi-v7a`, `x86`, `x86_64` |
| AAR bundles `libc++_shared.so` (and must match the app's) | **Wrong** | No `libc++_shared.so` in the AAR. No library lists it as `NEEDED` (only `libc`, `libm`, `libdl`, `liblog`, `libandroid`, `libonnxruntime.so`); libc++ is linked in statically and hidden. No STL clash, no packaging rule for it |
| 1.7B has the same file layout as the 0.6B | Confirmed | Same six files at the same paths (listed below). Its README: exported with the same Wasser1462 script (`--max-total-len 512`), needs sherpa-onnx ≥ 1.13.4. The 0.6B README credits the same exporter |
| `silero_vad.onnx` on huggingface.co in a k2-fsa or csukuangfj repo | Found | `csukuangfj/vad` (listed below). It is Silero v4 (same size as upstream's `silero_vad_v4.onnx`); the repo also has `silero_vad_v5.onnx`. The k2-fsa HF account has no VAD repo. Not exercised in a run |

Further facts later tasks need:

- **Swift product:** `.product(name: "sherpa-onnx", package: "sherpa-onnx")` (static; target `SherpaOnnx`,
  module `SherpaOnnx`, which imports the C module `SherpaOnnxC`). Do not pick `sherpa-onnx-shared`.
- **Swift initialisers crash on failure:** `SherpaOnnxOfflineRecognizer.init`, `createStream()` and
  `SherpaOnnxVoiceActivityDetectorWrapper.init(config:buffer_size_in_seconds:)` call `fatalError`
  when the C call returns nil. The engine must verify every model file (exists, size, SHA-256)
  before constructing them, or call `SherpaOnnxCreateOfflineRecognizer` /
  `SherpaOnnxCreateVoiceActivityDetector` directly and handle nil.
- **VAD:** Kotlin `SileroVadModelConfig(model, threshold = 0.5, minSilenceDuration = 0.25,
  minSpeechDuration = 0.25, windowSize = 512, maxSpeechDuration = 5.0)` inside
  `VadModelConfig(sileroVadModelConfig, tenVadModelConfig, sampleRate = 16000, numThreads = 1,
  provider = "cpu", debug)`, used as `Vad(assetManager = null, config)` with `acceptWaveform`,
  `flush`, `empty`, `front(): SpeechSegment(start, samples)`, `pop`. Swift
  `sherpaOnnxSileroVadModelConfig(…, maxSpeechDuration: 5.0)`. **The default `maxSpeechDuration`
  is 5 s on both platforms**; the engine must set it to the segment cap explicitly.
- **Kotlin recogniser:** `OfflineRecognizer(assetManager = null, config)` loads from files;
  `createStream()`, `decode(stream)`, `getResult(stream).text`, `release()`.
- **AAR contents:** `classes.jar` holds one package, `com.k2fsa.sherpa.onnx` (132 classes, Kotlin);
  manifest `package="com.k2fsa.sherpa.onnx"`, `minSdkVersion 21`. Per ABI four libraries; for
  arm64-v8a: `libonnxruntime.so` 22,249,560, `libsherpa-onnx-jni.so` 5,386,920,
  `libsherpa-onnx-c-api.so` 5,055,368, `libsherpa-onnx-cxx-api.so` 277,632 bytes; x86_64:
  25,581,120 / 5,913,864 / 5,619,648 / 272,672. The JNI library needs only `libonnxruntime.so`
  from the set, so the repack can keep just `libsherpa-onnx-jni.so` and `libonnxruntime.so`
  per ABI (about 27.6 MB arm64, 31.5 MB x86_64). Nothing in the app uses onnxruntime today, so
  no name clash.

### Catalogue

Revisions are the `main` commit read from the Hugging Face API on 2026-11-30.

**Qwen3-ASR 0.6B** — `csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25`, revision
`68818b2313fe77bd06f6a7c5068ff3ef59d02b8a`. All six downloaded and hashed locally; the LFS
SHA-256 values agree. Total 987,015,347 bytes.

| Path | Size (bytes) | SHA-256 |
| ---- | ------------ | ------- |
| `conv_frontend.onnx` | 44,148,281 | `d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e` |
| `encoder.int8.onnx` | 182,491,662 | `60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9` |
| `decoder.int8.onnx` | 755,914,231 | `4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771` |
| `tokenizer/merges.txt` | 1,671,853 | `8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5` |
| `tokenizer/tokenizer_config.json` | 12,487 | `4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c` |
| `tokenizer/vocab.json` | 2,776,833 | `ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910` |

**Qwen3-ASR 1.7B** — `thieunv-asilla/sherpa-onnx-qwen3-asr-1.7B-int8`, revision
`69eb686fd94a4a865bb5340a3d6ac0d7f1fec0d5`. The three ONNX files and `merges.txt` are from the API listing (LFS SHA-256, not downloaded); the two small tokenizer files were downloaded and hashed. Total
2,404,222,421 bytes.

| Path | Size (bytes) | SHA-256 |
| ---- | ------------ | ------- |
| `conv_frontend.onnx` | 48,080,441 | `3cb27a9fe94d95c938e476f2012b21aba2ec0bfceef33b0e58acd208946bafdd` |
| `encoder.int8.onnx` | 314,222,162 | `a5deedae034ece715de8ed204378d8c77f889af3a60c2566581135e84cced7cd` |
| `decoder.int8.onnx` | 2,037,458,645 | `c43c853fa6e97d08365cb8a5502b360b595cd43c00dc60e4d8ca7cc18cad460b` |
| `tokenizer/merges.txt` | 1,671,853 | `8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5` (same git blob `31349551…` as the 0.6B's) |
| `tokenizer/tokenizer_config.json` | 12,487 | `4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c` (downloaded at the pinned revision and hashed 2026-11-30; git blob `b9310984…` matches the listing; same bytes as the 0.6B's) |
| `tokenizer/vocab.json` | 2,776,833 | `ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910` (downloaded at the pinned revision and hashed 2026-11-30; git blob `4783fe10…` matches the listing; same bytes as the 0.6B's) |

**Silero VAD** — `csukuangfj/vad`, revision `fba88cd2e921609e7675c3aaf51e0b9b295da4bc`.

| Path | Size (bytes) | SHA-256 |
| ---- | ------------ | ------- |
| `silero_vad.onnx` | 1,807,522 | `a35ebf52fd3ce5f1469b2a36158dba761bc47b973ea3382b3186ca15b1f5af28` (downloaded and hashed) |
| `silero_vad_v5.onnx` (alternative, not downloaded) | 2,313,101 | `6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396` (LFS) |

### Command-line runs (0.6B, `sherpa-onnx-offline`, 4 threads, arm64 Mac)

macOS `say` clips converted to 16 kHz mono 16-bit WAV. Gatekeeper did not block the binary.

| Clip | Audio | Model load | Decode | RTF | Wall | Peak footprint | Text |
| ---- | ----- | ---------- | ------ | --- | ---- | -------------- | ---- |
| German (Anna) | 7.8 s | 2.85 s | 1.08 s | 0.14 | 3.99 s | 1.51 GB | "Kannst du mir bitte morgen das Buch mitbringen? Ich brauche es für die Prüfung am Freitag und danach gebe ich es dir sofort zurück." (one comma dropped) |
| English (Samantha) | 6.4 s | 2.16 s | 1.35 s | 0.21 | 3.57 s | — | "Could you please bring the book tomorrow? I need it for the exam on Friday, and I will give it back to you right after." (exact) |
| German, first 20 s of the long clip | 20 s | 2.26 s | 3.9 s | 0.20 | 6.24 s | 1.92 GB | correct to the cut |

Peak footprint is macOS `time -l` "peak memory footprint"; resident set was 1.32 GB and 1.48 GB.

### Segment cap

`max_total_len = 512` is the whole KV budget: prompt (15 tokens, a few more with a language
hint) **plus audio (13 tokens per second) plus the generated text**. When the audio alone
overflows it, sherpa-onnx logs "Truncating audio placeholders" and the output is garbage (the
40, 50 and 70 s runs returned the single word "language"). When the text runs into the limit,
generation **stops silently, with no log**. Separately, `max_new_tokens = 128` cuts the text
and logs "Result is truncated".

Prefixes of one 70 s German clip (about 4.6 text tokens per second of this speech):

| Audio | Text tokens | Prompt + audio + text | Outcome |
| ----- | ----------- | --------------------- | ------- |
| 10–26 s | 46–118 | 191–471 | complete |
| 28 s | 125 | 504 | cut by `max_new_tokens` (logged) |
| 30 s | 105 | 510 | cut by the KV budget, **silently** |
| 35 s | 40 | 510 | cut by the KV budget, silently |
| 40 s and longer | — | audio > 512 | audio truncated (logged), garbage output |

Result: **the 20 s cap stands.** At 20 s, prompt + audio take about 275 of 512, leaving about 237
text tokens (about 50 s worth of this speech rate). But `maxNewTokens = 128` is the tighter limit
for fast speech (128 tokens in 20 s is about 6.4 tokens per second), so the engine sets
`maxNewTokens = 256` and lets the KV budget be the only bound. Never raise the cap above about
25 s.

### Consequences for later tasks

- The Swift package works as listed (manifest and binary checked, not built in Xcode), so Task 6
  keeps the Swift package route; no vendoring switch.
- Android: drop the "`libc++_shared.so` must agree" check and its packaging rule; the repack keeps
  `libsherpa-onnx-jni.so` and `libonnxruntime.so` for `arm64-v8a` and `x86_64`.
- Both engines set `maxSpeechDuration = 20` on the Silero config (default 5) and `maxNewTokens =
  256` on the Qwen3 config.
- iOS: verify the model files before building the recogniser, because the Swift wrapper crashes
  instead of returning an error.
- The 1.7B stays in the catalogue. Two of its files (`tokenizer/tokenizer_config.json`,
  `tokenizer/vocab.json`, 2.8 MB together) have no SHA-256 in the API; the catalogue task must
  download those two small files at the pinned revision to hash them (needs Niklas's go-ahead).
- The VAD and the `language` option were not exercised on the Mac; the first device decode in
  Task 2 / 7 covers them.
- Memory: the 0.6B peaked at 1.5–1.9 GB footprint on the Mac for 8–20 s clips, consistent with the
  iPhone risk already listed.

## As built (2026-11-30)

Where the build differs from the design above:

1. **iOS library packaging.** The upstream Swift package was tried and rejected: a static package
   product is linked in every configuration, which added about 91 MB to the Release build. The
   frameworks are vendored under `ios/Vendor/SherpaOnnx` and linked through Debug-only build
   settings (Niklas's decision). The simulator slices are arm64 only. The vendored Swift wrapper is
   patched by a documented script.
2. **Release check pattern.** The check for library code in a Release binary uses the
   case-sensitive pattern `SherpaOnnx|sherpa_onnx|OrtGetApiBase|onnxruntime`; the plan's first
   pattern was corrected.
3. **Android packaging.** No `libc++_shared.so` packaging rule was needed. The vendored repository
   in `settings.gradle.kts` uses `exclusiveContent`, so only `com.k2fsa.sherpa` resolves from it.
4. **Engine settings after the Mac check.** `maxNewTokens = 256`; VAD `maxSpeechDuration = 20`,
   `minSilenceDuration = 0.5` and `minSpeechDuration = 0.25`; a segment still longer than the cap is
   split into equal pieces.
5. **Early Android load test skipped.** The hand-off after the engine task was skipped; Android is
   tested from the app.
6. **iOS `-qwenLoadTest` launch argument kept.** The iPhone load test has not been run yet, so the
   debug-only argument is still present.
7. **Metrics.** Decode time is measured at the engine boundary on both platforms: a `TimedEngine`
   wrapper around the test engine times only the engine's own `transcribe` and hands the figure
   back per run (a coroutine-context element on Android, a task-local on iOS). Waiting for the model
   slot or the session queue, and a reload the session makes after an eviction, are outside it; on
   Android `release()` now also clears the session's loaded model, so a run after an eviction, lock
   or trim loads again before the clock (and shows "Loading model…"). On iOS the span includes
   resampling to 16 kHz, which the Qwen engine does inside `transcribe`; Android resamples before
   its span. Peak memory: Android now resets `VmHWM` (`5` to `/proc/self/clear_refs`) at the start
   of each run, so it is a per-run peak like iOS's sampled `phys_footprint`, except when the kernel
   refuses the reset (then it is the process-lifetime peak; the panel does not say which) and when
   two runs overlap.
8. **iOS Whisper rows show no size.**
9. **Error text.** Download failures and engine failures are shown as a small set of fixed
   sentences, never as raw error text.
10. **Not yet run on a phone.** Both phone checks (iPhone and Android) are open.
11. **A model that does not load.** An installed model that sherpa-onnx cannot load shows the fixed
    sentence "The test model could not be loaded on this phone." on both platforms. On iOS the
    engine creates the recogniser and the VAD through the C API and checks for nil, instead of the
    Swift wrapper's initialisers, which crash. Missing files still show "This test model is not
    downloaded."
12. **iOS downloads keep the screen awake.** While a test model downloads, iOS sets
    `isIdleTimerDisabled` and restores the earlier value when the download ends, and the Developer
    screen says "Keep Shroud open until the download finishes." There is no background session and
    no resume on iOS; Android resumes from its `.part`.
13. **Keep across Log Out, debug only.** The wipe keeps the `qwen3-asr` directory only in debug
    builds. Debug and release share the app id, so a release build installed over a debug build
    deletes the test models at its next Log Out instead of keeping gigabytes no screen can delete.
14. **What reaches a release build.** The sherpa-onnx library, the engine, the coordinator and the
    test UI do not. Inert, unreachable support code does: on Android the Qwen model store,
    catalogue and download-state types and their strings (including the Hugging Face repository
    names and the menu title), on iOS the Qwen model store and the pinned downloader types, which
    only the Qwen store uses (normal Whisper downloads do not). The four licence entries of the
    debug-only components are listed in release builds too.
15. **Design files.** The `.pen` design files were deliberately not changed for this debug-only
    feature, including the Developer screen's download line.
16. **Language hint.** A Qwen3-ASR test run is told a language whenever the app has a good guess,
    which departs from the design's "otherwise the model detects per segment" (Engine): the pinned
    language if Qwen3-ASR supports it (a pin it lacks still means detect); else the chat's usual
    language, the history's leader when Qwen3-ASR supports it and it holds at least 60 % of the
    weight (a first guess); else the first of the phone's languages Qwen3-ASR supports; else
    detect (`TestLanguageHint` on both platforms). The caller of the coordinator's `run` works it
    out, reading the language history without writing it, so the coordinator still never names
    it; a Whisper test model keeps the pin only. A Developer switch, "Tell the model the language"
    (`transcription.test.languageHint`, on by default), turns it off: then the model detects, even
    with a pin. The result line ends with the language the model was told. Why, measured on a Mac
    with "Willst du mit zu Rewe kommen?": without a hint the 1.7B wrote "Reve", and on a less clear
    voice both models wrote Arabic or Chinese; told `German`, the 1.7B wrote "Rewe" and both stayed
    in German. A hotword list did not help. Two things to know: the hint forces the language, so
    a wrong guess makes the model write the note in the wrong language (the code at the end of the
    result line shows which one was told); and a chat with no history of its own uses the user's
    overall history across chats, as `TranscriptionLanguageMemory.history` returns it, so a new
    chat inherits the user's usual language. The way out is the switch, or a pin.
