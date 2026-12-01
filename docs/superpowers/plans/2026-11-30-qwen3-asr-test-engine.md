# Qwen3-ASR Test Engine Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let Niklas run Qwen3-ASR 0.6B and 1.7B (and this phone's Whisper models) on any voice note in a debug build of the iOS and Android apps, and see the text, time and memory beside the normal transcript.

**Architecture:** A second, test-only transcription path beside the normal one. A `TestTranscription` coordinator owns its own `TranscriptionSession`, a `SherpaQwenEngine` (sherpa-onnx) or a second Whisper engine instance, and an in-memory result per message. A debug-only `TranscriptionModelSlot` makes the normal and test paths take turns so only one model is loaded. Nothing on the test path touches message storage, sharing or the language history.

**Tech Stack:** Swift / SwiftUI (iOS 26.5), Kotlin / Compose (minSdk 30), sherpa-onnx 2.0.3 with ONNX Runtime, Silero VAD, Hugging Face downloads pinned by revision, size and SHA-256.

**Spec:** `docs/superpowers/specs/2026-11-30-qwen3-asr-test-engine-design.md`

## Global Constraints

- Debug builds only. iOS: every reference to sherpa-onnx and every new UI entry point is under `#if DEBUG`. Android: sherpa-onnx is `debugImplementation`; UI entry points are behind `BuildConfig.DEBUG`.
- Audio and text never leave the device, are never written to a temp file, and never appear in a log.
- A test transcript is never passed to `shareTranscript`, `applyOwnVoiceTranscript`, `AnnotationSender`, `LocalMessageStore` or `TranscriptionLanguageMemory`.
- Every downloaded file is checked for exact size and SHA-256 before use. Downloads go only to `huggingface.co` and its file CDN.
- No deprecated APIs; no `@Suppress` of a deprecation.
- Swift code carries the paired `// Human:` / `// Agent:` comments of `.cursor/rules/inline-documentation.mdc`; Kotlin follows the surrounding KDoc style.
- Android's native region in `android/app/build.gradle.kts` (lines 146–176) is not edited.
- Work in a worktree: `git fetch origin`, `git worktree add -b feature/qwen3-asr-test-engine <path> dev`, `git merge --ff-only origin/dev`. Catch up with `dev` again before the final test run.
- Commits: one per task, message starts `TASK:`, no AI attribution. The project rule allows a commit only on Niklas's explicit request; get his go-ahead for per-task commits before Task 1, otherwise leave each task's changes uncommitted and say so.
- Downloads of the library and the models during the work need Niklas's go-ahead each time (state file name, source and size).
- The `.pen` design files are deliberately not changed (debug-only UI); say so in the final summary.
- Test commands. iOS: `xcodebuild test -project ios/shroud.xcodeproj -scheme shroud -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.0'`. Android (from `android/`): `./gradlew :app:testDebugUnitTest`.

## Review Focus

1. **A note with no speech** (silence, a pocket recording): the VAD returns no segments. Expect the panel to say "No speech found", not an error or a crash. → Tasks 3, 5 and 10.
2. **A long note** (5 minutes, dozens of segments) and leaving the chat mid-run: expect the run to be cancelled, the model slot freed, and normal transcription to work straight after. → Tasks 5 and 10.
3. **A normal transcription requested while a test run is going** (a voice note sent with "Transcribe automatically" on): expect it to wait and then succeed, never fail or be cut short. → Tasks 4 and 9.
4. **A download that is interrupted, runs out of space, or returns different bytes**: expect a clear sentence, no half file in place, and a retry that resumes or restarts cleanly. → Tasks 2 and 7.
5. **The selected test model's files are deleted or the model fails to load**: expect a sentence in the panel and the Developer screen showing "Download" again, not a stuck "Loading model…". → Tasks 5, 6, 10, 11.

---

## Part 0 — Verify the facts (before any app code)

### Task 0: Verification spike on the Mac

Nothing from this task is committed except the findings written into the spec.

**Files:**
- Modify: `docs/superpowers/specs/2026-11-30-qwen3-asr-test-engine-design.md` (new section "Spike findings")

- [ ] **Step 1:** Ask Niklas for the go-ahead to download into the session scratchpad: the sherpa-onnx v2.0.3 macOS command-line build, `sherpa-onnx-2.0.3.aar` (52 MB), the iOS xcframework zip (21 MB) and the 0.6B model (0.99 GB) from `csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25`. Each goes in its own new, empty directory.
- [ ] **Step 2:** Confirm against the real files, and record each as confirmed or wrong: the root `Package.swift` and its binary targets; whether onnxruntime for iOS is static; the Swift API names for the Qwen3 config and for the per-stream `language` option; the Kotlin names `OfflineQwen3AsrModelConfig` and `OfflineStream.setOption`; the AAR's ABIs and whether it bundles `libc++_shared.so`.
- [ ] **Step 3:** List `thieunv-asilla/sherpa-onnx-qwen3-asr-1.7B-int8` and compare its file layout with the 0.6B's. If it differs, the 1.7B is dropped: record that and skip it in Tasks 2 and 7.
- [ ] **Step 4:** Find a `silero_vad.onnx` hosted on `huggingface.co` in a k2-fsa or csukuangfj repository. If there is none, stop and ask Niklas whether to bundle the 2 MB file in the debug build instead.
- [ ] **Step 5:** Run one German and one English clip (text-to-speech from macOS `say`, converted to 16 kHz mono WAV) through the sherpa-onnx offline command-line tool with the 0.6B. Expected: recognisable, punctuated text. Record the wall time, and how many seconds of audio fit before the tool logs a truncation (this fixes the segment cap; the default in this plan is 20 s).
- [ ] **Step 6:** Record for every model file and the VAD: repository, commit revision, path, exact size, SHA-256 (`shasum -a 256`). These values are the catalogue for Tasks 2 and 7.
- [ ] **Step 7:** Write "Spike findings" into the spec. If the Swift package does not work as listed, change Task 6's library step to "vendor the xcframeworks under `ios/Vendor/SherpaOnnx/` and wrap the C API" and tell Niklas before continuing.

---

## Part A — Android

All paths are under `android/app/src/`. Package root: `de.corespace.shroud`.

### Task 1: Model ids, engine release, session with its own pref key

**Files:**
- Modify: `main/java/de/corespace/shroud/core/transcription/TranscriptionTypes.kt` (enum at :12-22)
- Modify: `main/java/de/corespace/shroud/core/transcription/TranscriptionEngine.kt`
- Modify: `main/java/de/corespace/shroud/core/transcription/TranscriptionSession.kt`
- Modify: `main/java/de/corespace/shroud/core/transcription/WhisperCppEngine.kt` (constructor :38, `id` :47, `release()` :129)
- Test: `test/java/de/corespace/shroud/core/transcription/TranscriptionEngineTests.kt`

**Interfaces:**
- Produces:
  - `enum class TranscriptionModelFamily { Whisper, Qwen3 }`
  - `TranscriptionModelId.Qwen3_0_6B("qwen3-0.6b", "Qwen3-ASR 0.6B")`, `TranscriptionModelId.Qwen3_1_7B("qwen3-1.7b", "Qwen3-ASR 1.7B")`, `val TranscriptionModelId.family: TranscriptionModelFamily`
  - `TranscriptionModelId.whisperModels: List<TranscriptionModelId>` (Base, Small)
  - `interface TranscriptionEngine { …; suspend fun release() {} }`
  - `TranscriptionSession(engine, prefs, seal, modelKey: String = MODEL_KEY)`; `suspend fun release()` forwards to the engine
  - `WhisperCppEngine(…, id: String = ENGINE_ID)`

- [ ] **Step 1: Write the failing tests**

```kotlin
@Test fun qwenIdsRoundTripAndAreNotWhisper() {
    assertEquals(TranscriptionModelId.Qwen3_0_6B, TranscriptionModelId.fromRaw("qwen3-0.6b"))
    assertEquals(TranscriptionModelFamily.Qwen3, TranscriptionModelId.Qwen3_1_7B.family)
    assertEquals(listOf(TranscriptionModelId.Base, TranscriptionModelId.Small), TranscriptionModelId.whisperModels)
    assertEquals(TranscriptionModelId.Base, TranscriptionModelId.DEFAULT)
}

@Test fun whisperEngineRefusesAQwenModel() = runTest {
    val error = assertFailsWith<TranscriptionEngineError.ModelUnavailable> {
        whisperEngineUnderTest().prepare(TranscriptionModelId.Qwen3_0_6B)
    }
    assertNotNull(error.message)
}

@Test fun aSessionWithItsOwnKeyLeavesTheNormalSelectionAlone() = runTest {
    val prefs = fakePrefs()
    val normal = TranscriptionSession(FakeEngine("a"), prefs, openSeal)
    val test = TranscriptionSession(FakeEngine("b"), prefs, openSeal, modelKey = "transcription.test.model")
    test.select(TranscriptionModelId.Qwen3_0_6B)
    assertEquals(TranscriptionModelId.DEFAULT, normal.selectedModel)
    assertEquals(TranscriptionModelId.Qwen3_0_6B, test.selectedModel)
}
```

Use the file's existing fake engine and prefs helpers; `select` is whatever the existing setter at `TranscriptionSession.kt:51` is called.

- [ ] **Step 2:** Run `./gradlew :app:testDebugUnitTest --tests '*TranscriptionEngineTests*'`. Expected: FAIL (unresolved `Qwen3_0_6B`, `family`, `modelKey`).
- [ ] **Step 3:** Implement the Produces list. Every place that lists models for the user (the Transcription settings screen, `TranscriptionBenchmark`'s offer gate, `WhisperModelStore`'s catalogue lookup) must use `whisperModels`; search for `TranscriptionModelId.entries` and `.values()` and replace each. `WhisperCppEngine.prepare` throws `ModelUnavailable` for a non-Whisper family before touching the store. `WhisperCppEngine.release()` becomes the `override suspend fun release()`.
- [ ] **Step 4:** Run `./gradlew :app:testDebugUnitTest`. Expected: PASS, including the existing transcription tests.
- [ ] **Step 5:** Commit: `TASK: Add Qwen3-ASR model ids, an engine release hook and a per-session model pref key to Android transcription.`

### Task 2: Shared pinned downloader and the Qwen model store

**Files:**
- Create: `main/java/de/corespace/shroud/core/transcription/PinnedFileDownloader.kt`
- Create: `main/java/de/corespace/shroud/core/transcription/QwenModelStore.kt`
- Modify: `main/java/de/corespace/shroud/core/transcription/WhisperModelStore.kt` (download :171-245, verify :161-167, space check :156)
- Modify: `main/java/de/corespace/shroud/core/auth/WipeKeepList.kt` (:70)
- Test: `test/java/de/corespace/shroud/core/transcription/QwenModelStoreTest.kt`; existing `WhisperModelStoreTest.kt` must stay green unchanged

**Interfaces:**
- Produces:
  - `data class PinnedFile(val path: String, val sizeBytes: Long, val sha256: String)`
  - `class PinnedFileDownloader(http: OkHttpClient, usableSpace: (File) -> Long) { suspend fun fetch(url: String, target: File, file: PinnedFile, onBytes: (Long) -> Unit) }` — resumes from `target.part`, checks space plus the existing 50 MB margin, verifies size and SHA-256, then renames into place; throws the same error types `WhisperModelStore` throws today
  - `data class QwenModelSpec(val id: TranscriptionModelId, val repo: String, val revision: String, val files: List<PinnedFile>) { val totalBytes: Long }`
  - `object QwenModelCatalog { val vad: QwenModelSpec; val models: List<QwenModelSpec>; fun spec(id: TranscriptionModelId): QwenModelSpec? }` — values from Task 0 step 6
  - `class QwenModelStore(directory: File, downloader: PinnedFileDownloader) { fun isInstalled(id): Boolean; fun directory(id): File; fun vadFile(): File; suspend fun install(id, progress: (Double) -> Unit); fun deleteAll() }` with `companion { const val DIRECTORY = "qwen3-asr" }`
  - URL form: `https://huggingface.co/<repo>/resolve/<revision>/<path>`

- [ ] **Step 1: Write the failing tests** in `QwenModelStoreTest.kt`, using the MockWebServer pattern of `WhisperModelStoreTest`:

```kotlin
@Test fun everyCatalogueFileIsPinned() {
    (QwenModelCatalog.models + QwenModelCatalog.vad).forEach { spec ->
        assertTrue(spec.revision.matches(Regex("[0-9a-f]{40}")))
        spec.files.forEach { assertTrue(it.sizeBytes > 0); assertTrue(it.sha256.matches(Regex("[0-9a-f]{64}"))) }
    }
}
@Test fun installPutsEveryFileInPlaceAndReportsInstalled()      // 3 small fake files + vad, progress ends at 1.0
@Test fun aFileWithDifferentBytesFailsAndLeavesNothingInPlace() // same size, wrong hash → error, target absent, isInstalled false
@Test fun aShortFileFailsVerification()
@Test fun anInterruptedDownloadResumesFromThePartFile()         // second request carries a Range header
@Test fun tooLittleSpaceFailsBeforeAnyRequest()                 // usableSpace = 0 → error, server saw 0 requests
@Test fun deleteAllRemovesModelsAndVad()
@Test fun installNeverWritesIntoTheWhisperDirectory()
```

- [ ] **Step 2:** Run `./gradlew :app:testDebugUnitTest --tests '*QwenModelStoreTest*'`. Expected: FAIL (unresolved classes).
- [ ] **Step 3:** Move the download, resume, space-check and verify code out of `WhisperModelStore` into `PinnedFileDownloader` and have `WhisperModelStore` call it. Implement `QwenModelCatalog` and `QwenModelStore`; `install` fetches the VAD first if missing, then each model file, reporting bytes done ÷ `totalBytes`. Add `QwenModelStore.DIRECTORY` beside `WHISPER_DIR` in `WipeKeepList`.
- [ ] **Step 4:** Run `./gradlew :app:testDebugUnitTest`. Expected: PASS, `WhisperModelStoreTest` unchanged and green.
- [ ] **Step 5:** Commit: `TASK: Extract the pinned model downloader from WhisperModelStore and add a Qwen3-ASR model store with a hash-pinned catalogue.`

### Task 3: sherpa-onnx library and `SherpaQwenEngine`

**Files:**
- Create: `android/vendor/sherpa-onnx/` (file-based Maven repository holding the repacked AAR) and `android/vendor/sherpa-onnx/VENDORED.md`
- Modify: `android/settings.gradle.kts` (:17-19), `android/gradle/libs.versions.toml`, `android/app/build.gradle.kts` (dependencies block only; add a `packaging` rule only if `libc++_shared.so` is duplicated)
- Modify: `android/app/proguard-rules.pro` only if the debug build needs keep rules (debug is not minified; expected: no change)
- Create: `main/java/de/corespace/shroud/core/transcription/QwenLanguage.kt`
- Create: `main/java/de/corespace/shroud/core/transcription/QwenTranscriptJoin.kt`
- Create: `debug/java/de/corespace/shroud/core/transcription/SherpaQwenEngine.kt`
- Create: `debug/java/de/corespace/shroud/core/transcription/QwenEngineProvider.kt` and `release/java/de/corespace/shroud/core/transcription/QwenEngineProvider.kt`
- Create: `main/assets/licenses/` entries for sherpa-onnx, ONNX Runtime, Qwen3-ASR, Silero VAD
- Test: `test/java/de/corespace/shroud/core/transcription/QwenLanguageTest.kt`, `QwenTranscriptJoinTest.kt`
- Test: `androidTest/java/de/corespace/shroud/core/transcription/SherpaQwenEngineDeviceTest.kt`

**Interfaces:**
- Consumes: `QwenModelStore`, `TranscriptionEngine.release()`, model ids (Tasks 1–2)
- Produces:
  - `object QwenLanguage { fun name(code: String?): String? }`
  - `object QwenTranscriptJoin { fun join(parts: List<String>): String }`
  - `object QwenEngineProvider { fun create(store: QwenModelStore): TranscriptionEngine? }` — debug returns `SherpaQwenEngine(store)`, release returns `null`
  - `SherpaQwenEngine.ENGINE_ID = "sherpa-qwen3"`; `MAX_SEGMENT_SECONDS = 20f`; `THREADS = 4`

- [ ] **Step 1: Write the failing unit tests**

```kotlin
@Test fun mapsTheTwentyFiveSharedLanguages() {
    val expected = mapOf("en" to "English", "de" to "German", "es" to "Spanish", "fr" to "French",
        "it" to "Italian", "pt" to "Portuguese", "nl" to "Dutch", "pl" to "Polish", "ru" to "Russian",
        "tr" to "Turkish", "ar" to "Arabic", "hi" to "Hindi", "ja" to "Japanese", "ko" to "Korean",
        "zh" to "Chinese", "sv" to "Swedish", "da" to "Danish", "fi" to "Finnish", "cs" to "Czech",
        "el" to "Greek", "id" to "Indonesian", "th" to "Thai", "vi" to "Vietnamese", "ro" to "Romanian",
        "hu" to "Hungarian")
    expected.forEach { (code, name) -> assertEquals(name, QwenLanguage.name(code)) }
}
@Test fun theFiveMissingLanguagesAndNullMeanDetect() {
    listOf("uk", "he", "nb", "ca", "hr", null, "", "xx").forEach { assertNull(QwenLanguage.name(it)) }
}
@Test fun joinTrimsDropsEmptiesAndUsesOneSpace() {
    assertEquals("Hallo. Wie geht's?", QwenTranscriptJoin.join(listOf(" Hallo. ", "", "  ", "Wie geht's?\n")))
    assertEquals("", QwenTranscriptJoin.join(emptyList()))
}
```

- [ ] **Step 2:** Run `./gradlew :app:testDebugUnitTest --tests '*Qwen*'`. Expected: FAIL (unresolved).
- [ ] **Step 3:** Implement `QwenLanguage` and `QwenTranscriptJoin`. Run again. Expected: PASS.
- [ ] **Step 4:** Vendor the library. Repack `sherpa-onnx-2.0.3.aar` (from Task 0) to `arm64-v8a` and `x86_64` only, lay it out as a Maven repository under `android/vendor/sherpa-onnx/` with coordinates `com.k2fsa.sherpa:sherpa-onnx:2.0.3`, declare that directory in `settings.gradle.kts` as a `maven { url = uri("vendor/sherpa-onnx"); content { includeGroup("com.k2fsa.sherpa") } }` repository, add the version to `libs.versions.toml`, and add `debugImplementation(libs.sherpa.onnx)`. Write `VENDORED.md`: version, source URL, SHA-256 of the original AAR, what was removed, how to redo it. Add the four licence files.
- [ ] **Step 5:** Run `./gradlew :app:assembleDebug :app:verifyNoGoogleServices :app:verifyNoGoogleClasses`. Expected: BUILD SUCCESSFUL. If `libc++_shared.so` is reported twice, add `packaging { jniLibs { pickFirsts += "**/libc++_shared.so" } }` outside the native region and note the two libraries' NDK versions in `VENDORED.md`.
- [ ] **Step 6: Write the device test** `SherpaQwenEngineDeviceTest`:

```kotlin
@Test fun transcribesABundledGermanClip() {
    assumeTrue(store.isInstalled(TranscriptionModelId.Qwen3_0_6B))   // skipped when the model is not on the device
    val out = runBlocking { engine.prepare(TranscriptionModelId.Qwen3_0_6B); engine.transcribe(fixturePcm16k("de_sentence"), TranscriptionRequest()) }
    assertTrue(out.text.isNotBlank()); assertNull(out.languageProbability)
}
@Test fun silenceGivesEmptyTextNotAnError()   // 5 s of zeros → out.text == ""
@Test fun refusesAWhisperModel()              // prepare(Base) → ModelUnavailable
```

Use the speech fixture the existing `AndroidVoiceNoteTranscriptionDeviceTest` uses if it is German or English; otherwise add a short text-to-speech clip under `androidTest/assets/`.

- [ ] **Step 7:** Implement `SherpaQwenEngine` in the debug source set and both `QwenEngineProvider` objects. `prepare`: `ModelUnavailable` unless the family is Qwen3 and the store has the files; builds the sherpa `OfflineRecognizer` (`OfflineQwen3AsrModelConfig`, `numThreads = THREADS`) and the Silero VAD (`maxSpeechDuration = MAX_SEGMENT_SECONDS`, or the lower cap Task 0 found). `transcribe`: runs on one dedicated thread; VAD → for each segment a stream, `setOption("language", name)` when `QwenLanguage.name(request.language)` is non-null, decode; result `TranscriptionOutput(text = QwenTranscriptJoin.join(parts), language = request.language.takeIf { QwenLanguage.name(it) != null }, confidence = null, languageProbability = null)`. Checks coroutine cancellation between segments. `release()` frees the recognizer and VAD.
- [ ] **Step 8:** Run `./gradlew :app:testDebugUnitTest :app:assembleRelease`. Expected: PASS and BUILD SUCCESSFUL. Then check the release APK: `unzip -l app/build/outputs/apk/release/*.apk | grep -E "sherpa|onnxruntime"`. Expected: no output.
- [ ] **Step 9:** Commit: `TASK: Vendor sherpa-onnx 2.0.3 for debug builds and add the Qwen3-ASR engine with VAD segmenting on Android.`

**Hand-off to Niklas after Task 3 (spec "Order of work", step 2):** give him the command `./gradlew :app:connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=de.corespace.shroud.core.transcription.SherpaQwenEngineDeviceTest` and a one-off adb way to place the model (or do Task 6's download first if he prefers). He reports whether it loads, the time and the memory. If it does not load, stop and discuss before Tasks 4–6.

### Task 4: Model slot

**Files:**
- Create: `main/java/de/corespace/shroud/core/transcription/TranscriptionModelSlot.kt`
- Modify: `main/java/de/corespace/shroud/core/transcription/TranscriptionSession.kt`
- Modify: `main/java/de/corespace/shroud/di/TranscriptionModule.kt` (:86)
- Test: `test/java/de/corespace/shroud/core/transcription/TranscriptionModelSlotTest.kt`

**Interfaces:**
- Produces:
  - `enum class SlotOwner { Normal, Test }`
  - `class TranscriptionModelSlot { fun register(owner: SlotOwner, evict: suspend () -> Unit); suspend fun <T> run(owner: SlotOwner, block: suspend () -> T): T }` — one `block` at a time; when `owner` differs from the last owner that ran, the last owner's `evict` runs first
  - `TranscriptionSession(…, modelKey, slot: TranscriptionModelSlot? = null, slotOwner: SlotOwner = SlotOwner.Normal)` — its public `prepare` and `transcribe` each run inside `slot.run(slotOwner)`; the inner prepare that `transcribe` calls must not re-enter the slot
  - `TranscriptionModule.modelSlot: TranscriptionModelSlot?` — non-null only when `BuildConfig.DEBUG`

- [ ] **Step 1: Write the failing tests**

```kotlin
@Test fun switchingOwnerEvictsThePreviousOne()            // run(Normal){}, run(Test){} → Normal's evict called once, before Test's block
@Test fun sameOwnerTwiceDoesNotEvict()
@Test fun aRunningBlockIsNeverInterruptedByTheOtherOwner() // Normal block suspended on a gate; Test run started; Normal's evict not called until the gate opens and the block returns its value
@Test fun bothRequestedAtOnceBothFinish()                  // no deadlock: two async runs complete under runTest
@Test fun aThrowingBlockFreesTheSlot()
@Test fun aCancelledBlockFreesTheSlot()
@Test fun sessionTranscribeDoesNotDeadlockOnItsOwnPrepare() // session with a slot and a fake engine: transcribe returns
@Test fun sessionWithoutASlotBehavesAsBefore()
```

- [ ] **Step 2:** Run `./gradlew :app:testDebugUnitTest --tests '*TranscriptionModelSlotTest*'`. Expected: FAIL (unresolved).
- [ ] **Step 3:** Implement the slot with a `Mutex`, and wire it: `TranscriptionModule` creates `modelSlot` only when `BuildConfig.DEBUG`, passes it to the normal session with `SlotOwner.Normal`, and registers `SlotOwner.Normal`'s evictor as `whisperEngine.release()`.
- [ ] **Step 4:** Run `./gradlew :app:testDebugUnitTest`. Expected: PASS.
- [ ] **Step 5:** Commit: `TASK: Add a debug-only model slot so the normal and test transcription paths never hold two models at once on Android.`

### Task 5: Test coordinator

**Files:**
- Create: `main/java/de/corespace/shroud/core/transcription/test/TestTranscriptResult.kt`
- Create: `main/java/de/corespace/shroud/core/transcription/test/TestTranscription.kt`
- Modify: `main/java/de/corespace/shroud/di/TranscriptionModule.kt`
- Test: `test/java/de/corespace/shroud/core/transcription/test/TestTranscriptResultTest.kt`, `TestTranscriptionTest.kt`

**Interfaces:**
- Consumes: Tasks 1–4; `AudioPcmDecoder`; the existing `cleaned` text function `VoiceTranscriber.kt:114` uses; `TranscriptionLanguage`'s global pin
- Produces:
  - `data class TestTranscriptResult(val modelName: String, val text: String, val language: String?, val audioSeconds: Double, val decodeSeconds: Double, val peakMemoryBytes: Long) { val realTimeFactor: Double; val summaryLine: String }`
  - `sealed interface TestTranscriptState { LoadingModel; Transcribing; data class Done(val result: TestTranscriptResult); data class Failed(val message: String) }`
  - `class TestTranscription(…) { val selectedModel: StateFlow<TranscriptionModelId?>; fun select(model: TranscriptionModelId?); val states: StateFlow<Map<String, TestTranscriptState>>; fun run(messageId: String, audio: ByteArray); fun cancel(messageId: String); fun clear() }` — pref key `transcription.test.model`
  - `TranscriptionModule.testTranscription: TestTranscription?` — non-null only when `BuildConfig.DEBUG`
  - Sentences: no speech → `"No speech found"`; model missing → `"This test model is not downloaded."`; anything else → the engine error's own sentence

- [ ] **Step 1: Write the failing tests**

```kotlin
@Test fun summaryLineMatchesTheDesign() {
    val r = TestTranscriptResult("Qwen3-ASR 0.6B", "x", null, 12.4, 3.1, 1_503_238_554)
    assertEquals(0.25, r.realTimeFactor, 0.001)
    assertEquals("12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB", r.summaryLine)
    assertEquals("12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB · de", r.copy(language = "de").summaryLine)
}
@Test fun memoryUnderOneGigabyteShowsMegabytes()   // 524_288_000 → "500 MB"
@Test fun zeroLengthAudioHasRtfZero()

// TestTranscriptionTest — fake engines, fake decoder, spies for the forbidden collaborators
@Test fun aRunEndsInDoneWithCleanedTextAndTheModelName()
@Test fun emptyTextBecomesNoSpeechFound()
@Test fun aMissingModelFailsWithTheDownloadSentence()
@Test fun aRunNeverTouchesStoreSharingOrLanguageHistory()  // spies on message store, AnnotationSender, TranscriptionLanguageMemory record zero calls
@Test fun aQwenModelUsesTheQwenEngineAndAWhisperModelTheTestWhisperEngine() // ids "sherpa-qwen3" and "whispercpp-test"
@Test fun theGlobalPinIsPassedAsTheRequestLanguage()
@Test fun cancelStopsTheRunRemovesItsStateAndFreesTheSlot() // afterwards slot.run(Normal) completes
@Test fun clearCancelsEverythingAndEmptiesStates()
@Test fun selectingOffReleasesTheTestEngine()
@Test fun decodeTimeExcludesModelLoad()                     // fake clock: prepare 5 s, transcribe 2 s → decodeSeconds == 2.0
```

- [ ] **Step 2:** Run `./gradlew :app:testDebugUnitTest --tests '*TestTranscript*'`. Expected: FAIL (unresolved).
- [ ] **Step 3:** Implement. The coordinator owns `TranscriptionSession(engine, prefs, seal, modelKey = "transcription.test.model", slot, SlotOwner.Test)`, swaps its engine with `session.use(…)` by model family (`QwenEngineProvider.create(store)` or `WhisperCppEngine(…, id = "whispercpp-test")`), registers `SlotOwner.Test`'s evictor as `session.release()`, reads peak memory the way `TranscriptionBenchmark` reads `VmHWM`, and takes a `clock: () -> Long` for the test. `TranscriptionModule` also releases the test engine in its existing trim and lock listeners.
- [ ] **Step 4:** Run `./gradlew :app:testDebugUnitTest`. Expected: PASS.
- [ ] **Step 5:** Commit: `TASK: Add the Android test-transcription coordinator, kept apart from message storage, sharing and the language history.`

### Task 6: Developer screen, menu item and panel

**Files:**
- Create: `main/java/de/corespace/shroud/ui/settings/DeveloperScreen.kt`
- Modify: `main/java/de/corespace/shroud/ui/settings/SettingsDestination.kt` (:40), `SettingsScreen.kt` (:404)
- Modify: `main/java/de/corespace/shroud/ui/conversation/menu/MessageMenuAction.kt` (:17)
- Create: `main/java/de/corespace/shroud/ui/conversation/bubble/TestTranscriptPanel.kt`
- Modify: `main/java/de/corespace/shroud/ui/conversation/bubble/VoiceBubble.kt` (below `TranscriptDrawer`, :838), `BubbleServices.kt` (:176-191), `ConversationViewModel.kt` (menu building near :888)
- Test: `test/java/de/corespace/shroud/ui/settings/DeveloperScreenStateTest.kt`, `test/java/de/corespace/shroud/ui/conversation/menu/MessageMenuActionTest.kt` (create or extend the existing menu test)

**Interfaces:**
- Consumes: `TestTranscription`, `QwenModelStore`, `QwenModelCatalog`, `WhisperModelStore`
- Produces:
  - `data class DeveloperModelRow(val model: TranscriptionModelId, val title: String, val size: String, val status: Status, val note: String?) { enum class Status { Installed, Download, Downloading } }`
  - `fun developerRows(qwen: QwenModelStore, whisper: WhisperModelStore, downloading: TranscriptionModelId?): List<DeveloperModelRow>`
  - `MessageMenuAction.TranscribeWithTestModel("Transcribe with test model")`
  - Exact copy: screen title `Developer`; section `Test transcription model`; first option `Off`; 1.7B note `Unofficial build. May not load on this phone.`; button `Delete downloaded test models`; panel header `Test · <model name>`; panel states `Loading model…`, `Transcribing…`; panel button `Copy`

- [ ] **Step 1: Write the failing tests**

```kotlin
@Test fun rowsListQwenThenWhisperWithSizesAndStatus()   // Qwen 0.6B "0.99 GB", Qwen 1.7B "2.4 GB" with the note, then Base, Small; Installed vs Download from the stores
@Test fun theDownloadingModelShowsDownloading()
@Test fun theMenuOffersTheTestItemOnlyForAVoiceNoteWithFullMediaWhenATestModelIsSelected()
@Test fun theMenuNeverOffersTheTestItemWhenTestTranscriptionIsNull() // the release case
```

- [ ] **Step 2:** Run `./gradlew :app:testDebugUnitTest --tests '*DeveloperScreenStateTest*' --tests '*MessageMenuActionTest*'`. Expected: FAIL.
- [ ] **Step 3:** Implement with the existing settings components (`ToggleRow`, `DownloadCard`, the radio rows the language list uses) and design tokens. The Developer row and route exist only when `BuildConfig.DEBUG`. Picking a model that is not installed starts `install` with progress and a Cancel; a failed download shows its sentence and returns the row to `Download`. "Delete downloaded test models" calls `QwenModelStore.deleteAll()` and `select(null)`. The menu action calls `TestTranscription.run(message.id, audioBytes)` with the same decrypted bytes the tap-to-transcribe path at `BubbleServices.kt:176-191` reads. `TestTranscriptPanel` renders the state for the message id under the transcript drawer; Copy puts the text and summary line on the clipboard. Leaving the conversation calls `TestTranscription.clear()`.
- [ ] **Step 4:** Run `./gradlew :app:testDebugUnitTest :app:lintDebug :app:assembleDebug :app:assembleRelease`. Expected: PASS / BUILD SUCCESSFUL.
- [ ] **Step 5:** Commit: `TASK: Add the debug-only Developer screen, the "Transcribe with test model" menu item and the test transcript panel on Android.`

---

## Part B — iOS

Part B mirrors Part A; it can run in parallel with it after Task 0. All paths are under `ios/`. Source folders are file-system-synchronised, so new files need no project edits.

### Task 7: Model ids, engine unload, session key, pinned downloader and model store

**Files:**
- Modify: `shroud/Services/Transcription/TranscriptionTypes.swift` (enum :5-23), `TranscriptionEngine.swift`, `TranscriptionSession.swift` (:22, :34-49), `WhisperKitEngine.swift` (:9-10)
- Create: `shroud/Services/Transcription/PinnedModelDownloader.swift`, `QwenModelStore.swift`
- Modify: `shroud/Services/Auth/DeviceDataWipe.swift` (:235-236)
- Test: `shroudTests/TranscriptionEngineTests.swift`, new `shroudTests/QwenModelStoreTests.swift`

**Interfaces:**
- Produces:
  - `enum TranscriptionModelFamily { case whisper, qwen3 }`; cases `.qwen3_0_6b = "qwen3-0.6b"`, `.qwen3_1_7b = "qwen3-1.7b"`; `var family`; `var displayName` ("Qwen3-ASR 0.6B", "Qwen3-ASR 1.7B"); `static var whisperModels: [TranscriptionModelID]` (base, small, medium)
  - `protocol TranscriptionEngine { …; func unload() async }` with an empty default in an extension
  - `TranscriptionSession.init(engine:, modelKey: String = "transcription.model")`; `func unload() async`
  - `WhisperKitEngine.init(id: String = "whisperkit")`; `func unload()` drops the loaded WhisperKit instance
  - `struct PinnedFile: Sendable { let path: String; let sizeBytes: Int64; let sha256: String }`
  - `struct PinnedModelDownloader { init(session: URLSession, freeSpace: @escaping @Sendable (URL) -> Int64); func fetch(_ url: URL, to target: URL, file: PinnedFile, onBytes: @escaping @Sendable (Int64) -> Void) async throws }`
  - `struct QwenModelSpec`, `enum QwenModelCatalog` (same shape and values as Android Task 2)
  - `actor QwenModelStore { init(directory: URL, downloader: PinnedModelDownloader); func isInstalled(_:) -> Bool; func directory(for:) -> URL; func vadFile() -> URL; func install(_:progress:) async throws; func deleteAll() }` — directory `Application Support/qwen3-asr`, excluded from backup

- [ ] **Step 1: Write the failing tests** (Swift Testing, as the existing files use):

```swift
@Test func qwenIDsRoundTripAndAreNotOfferedAsWhisperModels() {
    #expect(TranscriptionModelID(rawValue: "qwen3-0.6b") == .qwen3_0_6b)
    #expect(TranscriptionModelID.qwen3_1_7b.family == .qwen3)
    #expect(TranscriptionModelID.whisperModels == [.base, .small, .medium])
}
@Test func whisperKitRefusesAQwenModel() async          // prepare(.qwen3_0_6b) throws .modelUnavailable without a network request
@Test func aSessionWithItsOwnKeyLeavesTheNormalSelectionAlone() async
@Test func aTestWhisperEngineHasItsOwnReadyMarker() async // id "whisperkit-test" → key "transcription.whisperkit-test.ready"

// QwenModelStoreTests — URLProtocol stub
@Test func everyCatalogueFileIsPinned()
@Test func installPutsEveryFileInPlaceAndReportsInstalled() async throws
@Test func aFileWithDifferentBytesFailsAndLeavesNothingInPlace() async
@Test func aShortFileFailsVerification() async
@Test func tooLittleSpaceFailsBeforeAnyRequest() async
@Test func anInterruptedDownloadLeavesNothingInPlaceAndASecondInstallSucceeds() async throws
@Test func deleteAllRemovesModelsAndVad() async throws
@Test func theModelDirectoryIsExcludedFromBackup() async throws
@Test func downloadsNeverWriteUnderTmp() async throws   // same check as VoiceTranscriberTests.transcribingANoteWritesNothingUnderTmp, for the final files
```

- [ ] **Step 2:** Run the iOS test command with `-only-testing:shroudTests/QwenModelStoreTests -only-testing:shroudTests/TranscriptionEngineTests`. Expected: FAIL to compile (unknown members).
- [ ] **Step 3:** Implement. `TranscriptionModelID` stays `CaseIterable`; replace every user-facing use of `allCases` with `whisperModels`. `selectedModel` for the default key falls back to `.small` when the stored value is not a Whisper model. The downloader streams to a `.part` file inside the model directory (never `tmp`), hashes with CryptoKit `SHA256` incrementally, and moves into place only after size and hash match. Add the `qwen3-asr` directory beside the `huggingface` entries in `DeviceDataWipe`.
- [ ] **Step 4:** Run the full iOS test command. Expected: PASS.
- [ ] **Step 5:** Commit: `TASK: Add Qwen3-ASR model ids, an engine unload hook, a per-session model key and a hash-pinned model store to iOS transcription.`

### Task 8: sherpa-onnx package and `SherpaQwenEngine`

**Files:**
- Modify: `shroud.xcodeproj/project.pbxproj` (new `XCRemoteSwiftPackageReference` at exact version 2.0.3, product linked to the app target) and `Package.resolved`; or, if the fetch is truncated, `Vendor/SherpaOnnx/Package.swift` with a local binary target as `Vendor/WebRTC` does
- Create: `shroud/Services/Transcription/QwenLanguage.swift`, `QwenTranscriptJoin.swift`, `SherpaQwenEngine.swift` (whole file under `#if DEBUG`)
- Modify: `shroud/Resources/OpenSourceLicenses.json` (four entries, after `whisper-model` at :131)
- Test: `shroudTests/QwenLanguageTests.swift`, `shroudTests/SherpaQwenEngineTests.swift`

**Interfaces:**
- Consumes: Task 7
- Produces:
  - `enum QwenLanguage { static func name(for code: String?) -> String? }`, `enum QwenTranscriptJoin { static func join(_ parts: [String]) -> String }` — same tables and behaviour as Android Task 3
  - `actor SherpaQwenEngine: TranscriptionEngine { init(store: QwenModelStore); let id = "sherpa-qwen3" }`; `transcribe(fileURL:)` throws `.unavailable` (the test path only passes samples)

- [ ] **Step 1: Write the failing tests:** the two `QwenLanguage` tests and the `join` test from Android Task 3, translated one to one; plus

```swift
@Test func refusesAWhisperModel() async                  // prepare(.small) throws .modelUnavailable
@Test func refusesAQwenModelThatIsNotInstalled() async   // empty store → .modelUnavailable, no crash
```

- [ ] **Step 2:** Run with `-only-testing:shroudTests/QwenLanguageTests -only-testing:shroudTests/SherpaQwenEngineTests`. Expected: FAIL to compile.
- [ ] **Step 3:** Add the package and implement the three files. The engine resamples to 16 kHz with the converter `WhisperKitEngine` already uses for samples, then follows Android Task 3 step 7 exactly: Silero VAD with the 20 s cap (or Task 0's), one stream per segment, the `language` option when `QwenLanguage.name(for:)` is non-nil, `Task.checkCancellation()` between segments, output with `confidence` and `languageProbability` nil. `unload()` frees the recognizer and VAD. Does not call `VoiceActivity`.
- [ ] **Step 4:** Run the full iOS test command. Expected: PASS.
- [ ] **Step 5: Release check.** Build Release for a device (`xcodebuild build -project ios/shroud.xcodeproj -scheme shroud -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO`), then on the built app: `nm -gU <App>.app/<binary> | grep -cE "SherpaOnnx|sherpa_onnx|OrtGetApiBase|onnxruntime"` and `ls <App>.app/Frameworks`. Expected: count 0 and no sherpa or onnxruntime framework. (Amended 2026-11-30: the first pattern, `-ciE "sherpa|onnxruntime|Ort[A-Z]"`, matched ordinary symbols such as "Support" and "sorted" and could never print 0.) If either fails, stop and raise the per-configuration linking fallback with Niklas (spec, "The library").
- [ ] **Step 6:** Commit: `TASK: Add sherpa-onnx 2.0.3 and the Qwen3-ASR engine with VAD segmenting to iOS debug builds.`

**Hand-off to Niklas after Task 8:** a temporary debug-only launch argument `-qwenLoadTest` that downloads the 0.6B if needed, decodes a bundled text-to-speech clip and prints time and `phys_footprint` to the Xcode console (numbers only, no text). He runs it on his iPhone and reports. If the app is killed: set threads to 2 and retry; if it still dies, stop and discuss approach B's iPhone half. Remove the launch argument in Task 11.

### Task 9: Model slot

**Files:**
- Create: `shroud/Services/Transcription/TranscriptionModelSlot.swift`
- Modify: `shroud/Services/Transcription/TranscriptionSession.swift` (:12, :55-107)
- Test: `shroudTests/TranscriptionModelSlotTests.swift`

**Interfaces:**
- Produces:
  - `enum SlotOwner: Sendable { case normal, test }`
  - `actor TranscriptionModelSlot { static let shared; func register(_ owner: SlotOwner, evict: @escaping @Sendable () async -> Void); func run<T: Sendable>(_ owner: SlotOwner, _ body: @Sendable () async throws -> T) async throws -> T }` — whole type under `#if DEBUG`
  - `TranscriptionSession.init(engine:, modelKey:, slotOwner: SlotOwner = .normal)` under `#if DEBUG`; the public `prepare` and both `transcribe` functions run their existing bodies inside `TranscriptionModelSlot.shared.run(slotOwner)` under `#if DEBUG` and directly otherwise. `TranscriptionSession.shared` registers `.normal`'s evictor as its own `unload()`.

- [ ] **Step 1: Write the failing tests** — the eight tests of Android Task 4, translated one to one (`switchingOwnerEvictsThePreviousOne`, `sameOwnerTwiceDoesNotEvict`, `aRunningBodyIsNeverInterruptedByTheOtherOwner`, `bothRequestedAtOnceBothFinish`, `aThrowingBodyFreesTheSlot`, `aCancelledBodyFreesTheSlot`, `sessionTranscribeDoesNotDeadlockOnItsOwnPrepare`, `aNormalSessionStillTranscribesWithAFakeEngine`). Use a fresh `TranscriptionModelSlot()` per test, not `shared`.
- [ ] **Step 2:** Run with `-only-testing:shroudTests/TranscriptionModelSlotTests`. Expected: FAIL to compile.
- [ ] **Step 3:** Implement. The actor must serialise across its own suspension points (an explicit waiter queue; actor reentrancy alone does not give mutual exclusion). Give the session an injectable slot for tests, defaulting to `shared`.
- [ ] **Step 4:** Run the full iOS test command. Expected: PASS, including `VoiceTranscriberTests`.
- [ ] **Step 5:** Commit: `TASK: Add a debug-only model slot so the normal and test transcription paths never hold two models at once on iOS.`

### Task 10: Test coordinator

**Files:**
- Create: `shroud/Services/Transcription/TestTranscription.swift` (under `#if DEBUG`), `shroud/Services/Transcription/TestTranscriptResult.swift`
- Test: `shroudTests/TestTranscriptResultTests.swift`, `shroudTests/TestTranscriptionTests.swift`

**Interfaces:**
- Consumes: Tasks 7–9; `InMemoryAudioDecoder.decode`; `VoiceTranscript.cleaned`; `TranscriptionLanguage.pinnedLanguage`
- Produces:
  - `struct TestTranscriptResult: Sendable, Equatable { let modelName: String; let text: String; let language: String?; let audioSeconds: Double; let decodeSeconds: Double; let peakMemoryBytes: UInt64; var realTimeFactor: Double { get }; var summaryLine: String { get } }`
  - `enum TestTranscriptState: Equatable { case loadingModel, transcribing, done(TestTranscriptResult), failed(String) }`
  - `@MainActor @Observable final class TestTranscription { static let shared; var selectedModel: TranscriptionModelID? { get set }; private(set) var states: [String: TestTranscriptState]; func run(messageID: String, audioData: Data); func cancel(messageID: String); func clear() }` — UserDefaults key `transcription.test.model`; sentences as in Android Task 5

- [ ] **Step 1: Write the failing tests** — the three `TestTranscriptResult` tests and the ten `TestTranscription` tests of Android Task 5, translated one to one, with the same values (`12.4`, `3.1`, `1_503_238_554` → `"12.4 s audio · 3.1 s · RTF 0.25 · 1.4 GB"`). The isolation test injects the coordinator's collaborators and asserts it was given no reference to `MessagingController`, `LocalMessageStore` or `TranscriptionLanguageMemory` (its initialiser takes only a session factory, a decoder, a clock and a memory probe). The Whisper test engine id is `whisperkit-test`.
- [ ] **Step 2:** Run with `-only-testing:shroudTests/TestTranscriptResultTests -only-testing:shroudTests/TestTranscriptionTests`. Expected: FAIL to compile.
- [ ] **Step 3:** Implement. Decode in a detached task as `VoiceTranscriber.swift:137` does; sample `task_vm_info.phys_footprint` on a timer during the run and keep the maximum; unload the test engine on `UIApplication.didReceiveMemoryWarningNotification`, on app lock (the notification the app already posts for it), and when `selectedModel` becomes nil.
- [ ] **Step 4:** Run the full iOS test command. Expected: PASS.
- [ ] **Step 5:** Commit: `TASK: Add the iOS test-transcription coordinator, kept apart from message storage, sharing and the language history.`

### Task 11: Developer screen, menu item and panel

**Files:**
- Create: `shroud/Features/Main/DeveloperSettingsView.swift`, `shroud/ShroudUI/Components/TestTranscriptPanel.swift` (both under `#if DEBUG`)
- Modify: `shroud/Features/Main/SettingsView.swift` (row near :498, route near :207)
- Modify: `shroud/Features/Main/ConversationView.swift` (the message long-press menu, near :880-883 and :2243-2254; tap-transcribe path :1722-1741 for where the note's bytes come from)
- Modify: `shroud/ShroudUI/Components/VoiceMessageBubble.swift` (below `transcriptDrawer`, :633)
- Test: `shroudTests/DeveloperSettingsTests.swift`

**Interfaces:**
- Consumes: `TestTranscription`, `QwenModelStore`, `QwenModelCatalog`
- Produces: `struct DeveloperModelRow` and `func developerRows(...)` with the same fields, order and exact copy as Android Task 6 (Whisper rows: base, small, medium; a Whisper row's status comes from the existing "installed" check)

- [ ] **Step 1: Write the failing tests** — the row tests of Android Task 6, translated, plus `theMenuOffersTheTestItemOnlyForAVoiceNoteWhenATestModelIsSelected` against whatever pure function builds the long-press menu's items (extract one from `ConversationView` if the list is built inline).
- [ ] **Step 2:** Run with `-only-testing:shroudTests/DeveloperSettingsTests`. Expected: FAIL to compile.
- [ ] **Step 3:** Implement with the components and tokens `TranscriptionLanguageView.swift` uses (its download card at :99-129 is the model for progress and Cancel). Behaviour as Android Task 6 step 3; the panel is cleared in the conversation's `onDisappear`. Remove the `-qwenLoadTest` launch argument from Task 8.
- [ ] **Step 4:** Run the full iOS test command, then a Release build and the Task 8 step 5 check again. Expected: PASS; count 0.
- [ ] **Step 5:** Commit: `TASK: Add the debug-only Developer screen, the "Transcribe with test model" menu item and the test transcript panel on iOS.`

---

## Part C — Finish

### Task 12: Catch up, full verification, hand over

- [ ] **Step 1:** `git fetch origin`, merge `dev` and `origin/dev` into the feature branch; resolve conflicts in `VoiceMessageBubble.swift` and `VoiceBubble.kt` if the voice-take work has landed.
- [ ] **Step 2:** Run the full iOS test command and `./gradlew :app:testDebugUnitTest :app:lintDebug :app:verifyNoMaterial :app:verifyNoGoogleServices :app:verifyNoGoogleClasses :app:assembleRelease`. Expected: all pass. Repeat both release checks (Task 3 step 8, Task 8 step 5).
- [ ] **Step 3:** Search the diff for `@Deprecated`, `@Suppress("DEPRECATION")`, `print(`/`Log.` calls that could carry audio or text, and any write under `tmp`/`cacheDir` on the new paths. Expected: none.
- [ ] **Step 4:** Add a short "Test transcription models (debug builds)" section to `docs/architecture.md` beside the transcription paragraph (:328) and a line to `android/README.md`; record the pinned revisions and hashes in the spec.
- [ ] **Step 5:** Hand Niklas the manual checklist from the spec's Tests section (both phones: download each model, a short and a 2-minute note, German and English, sent and received; panel, numbers, Cancel, Delete, app lock mid-run, peer shows nothing; then the 1.7B). If the 1.7B fails to load on both phones, remove it from both catalogues and the Developer rows, and record the result in the spec. State in the summary that the `.pen` files were deliberately not changed. Do not merge into `dev` until he says the checks passed and asks for the merge.
