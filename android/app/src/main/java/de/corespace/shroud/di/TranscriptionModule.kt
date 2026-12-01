package de.corespace.shroud.di

import android.annotation.SuppressLint
import android.app.ActivityManager
import android.content.ComponentCallbacks2
import android.content.Context
import android.os.storage.StorageManager
import de.corespace.shroud.AppContainer
import de.corespace.shroud.AppModule
import de.corespace.shroud.BuildConfig
import de.corespace.shroud.ShroudApplication
import de.corespace.shroud.core.keys.SealedLocalState
import de.corespace.shroud.core.storage.PrefsFiles
import de.corespace.shroud.core.transcription.PinnedFileDownloader
import de.corespace.shroud.core.transcription.MemoryReading
import de.corespace.shroud.core.transcription.ModelReleaseHooks
import de.corespace.shroud.core.transcription.ProcessMemory
import de.corespace.shroud.core.transcription.QwenLoadInFlight
import de.corespace.shroud.core.transcription.QwenModelStore
import de.corespace.shroud.core.transcription.TranscriptionBenchmark
import de.corespace.shroud.core.transcription.TranscriptionLanguage
import de.corespace.shroud.core.transcription.SherpaNative
import de.corespace.shroud.core.transcription.SherpaQwenEngine
import de.corespace.shroud.core.transcription.SlotOwner
import de.corespace.shroud.core.transcription.TestLanguageHint
import de.corespace.shroud.core.transcription.TranscriptionLanguageMemory
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.TranscriptionModelSlot
import de.corespace.shroud.core.transcription.TranscriptionSession
import de.corespace.shroud.core.transcription.VoiceTranscriber
import de.corespace.shroud.core.transcription.VoiceTranscript
import de.corespace.shroud.core.transcription.VoiceTranscription
import de.corespace.shroud.core.transcription.WhisperCppEngine
import de.corespace.shroud.core.transcription.WhisperModelFile
import de.corespace.shroud.core.transcription.WhisperModelStore
import de.corespace.shroud.core.transcription.test.QwenDownloads
import de.corespace.shroud.core.transcription.test.TestTranscription
import de.corespace.shroud.core.voice.AudioPcmDecoder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.withContext
import java.io.File
import java.io.IOException
import java.util.UUID

/**
 * On-device transcription (00-plan §1.7.13, P7). Owner: W2-WHISPER (native engine, model
 * store, benchmark), then W3-TRANSCRIPTION — the [voice] `VoiceTranscription` behind the seam
 * W2-INT published. The app transcribes with Qwen3-ASR 0.6B ([qwenModels], [SherpaQwenEngine]);
 * Whisper ([whisperModels], `WhisperContext`) remains for the debug test path and the benchmark.
 *
 * Created empty by W0-A; only the owner fills it (00-plan §2.0 rule 3, §2.6). Nobody else
 * constructs this package's classes: other packages reach them through this module.
 */
class TranscriptionModule(container: AppContainer) : AppModule(container) {
    /**
     * Whisper weights in `noBackupFilesDir/whisper` (00-plan §1.5): public files, kept across Log
     * Out. Downloads through a client derived from the base OkHttp client (shared pool, no Shroud
     * token), from the pinned Hugging Face revision.
     */
    val whisperModels: WhisperModelStore by lazy {
        WhisperModelStore(
            directory = File(container.appContext.noBackupFilesDir, WhisperModelStore.DIRECTORY),
            http = container.net.http,
            usableSpace = ::allocatableBytes,
        )
    }

    /**
     * Qwen3-ASR weights in `noBackupFilesDir/qwen3-asr`: the app's 0.6B (and in debug builds the
     * 1.7B test model). Public files, kept across Log Out, downloaded through the same client and
     * free-space check as [whisperModels].
     */
    val qwenModels: QwenModelStore by lazy {
        QwenModelStore(
            directory = File(container.appContext.noBackupFilesDir, QwenModelStore.DIRECTORY),
            downloader = PinnedFileDownloader(container.net.http, ::allocatableBytes),
        )
    }

    /**
     * Debug-only: Settings › Developer's Qwen download, kept here so it outlives the screen and
     * cannot be started twice. Selects a model only after its install succeeded. Its delete removes
     * the 1.7B test model only, never the app's 0.6B or the VAD. Not touched in a release build.
     */
    val qwenDownloads: QwenDownloads by lazy {
        QwenDownloads(
            install = { id, progress -> qwenModels.install(id, progress) },
            deleteTestModels = { qwenModels.delete(TranscriptionModelId.Qwen3_1_7B) },
            scope = testScope,
            selection = { testTranscription?.selectedModel?.value },
            isInstalled = qwenModels::isInstalled,
        )
    }

    /**
     * Voice-note transcription for the composer and the bubbles (plan §1.7.13 `VoiceTranscription`).
     * Built on [qwenModels] and [SherpaQwenEngine] (Qwen3-ASR 0.6B, downloaded on first use).
     * [VoiceTranscription.Unavailable] stays the fallback object; this is never that object. The
     * sherpa-onnx library missing makes [VoiceTranscription.isAvailable] false and
     * [VoiceTranscriber.transcribe] fail, without downloading a model.
     */
    val voice: VoiceTranscription by lazy { transcriber }

    private val voicePrefs by lazy {
        container.appContext.getSharedPreferences(PrefsFiles.VOICE, Context.MODE_PRIVATE)
    }

    /** Sealed per-chat language stats. A locked history key records nothing and does not throw. */
    private val languageMemory: TranscriptionLanguageMemory by lazy {
        TranscriptionLanguageMemory(
            file = File(
                container.appContext.noBackupFilesDir,
                "${TranscriptionLanguageMemory.DIRECTORY}/${TranscriptionLanguageMemory.FILE_NAME}",
            ),
            state = container.keys.sealedLocalState,
            seal = container.storageSeal,
        )
    }

    private val language: TranscriptionLanguage by lazy {
        TranscriptionLanguage(voicePrefs, container.storageSeal)
    }

    /** Runs the app engine's releases for callers that cannot suspend (chat lock, memory trim). */
    private val releaseScope by lazy { CoroutineScope(SupervisorJob() + Dispatchers.Default) }

    /**
     * The app's Qwen3-ASR engine (id `sherpa-qwen3`): downloads the 0.6B on first use. Its lock and
     * trim hooks are installed with [session], which shares its [SherpaQwenEngine.lockState]. It
     * loads only with enough free memory ([availableMemory]) and remembers a load that ended the
     * process under [QwenLoadInFlight.APP_KEY] in [voicePrefs].
     */
    private val qwenEngine: SherpaQwenEngine by lazy {
        SherpaQwenEngine.forApp(
            qwenModels,
            QwenLoadInFlight(voicePrefs, container.storageSeal, QwenLoadInFlight.APP_KEY),
            ::availableMemory,
        )
    }

    /**
     * Keeps the app's model and the debug-only test model from being loaded together. Null in
     * release builds, where the session runs without a slot. Normal's evictor is the app Qwen
     * engine's [SherpaQwenEngine.release]; the slot runs it only when no normal decode is running.
     */
    val modelSlot: TranscriptionModelSlot? by lazy {
        if (BuildConfig.DEBUG) TranscriptionModelSlot() else null
    }

    /**
     * The app's session: always Qwen3-ASR 0.6B ([TranscriptionSession.forApp]), whatever
     * `transcription.model` holds. The model is freed when chats lock and when the process is
     * backgrounded ([ModelReleaseHooks.forAppEngine]), so the 1.5 to 1.9 GB are not held for a phone
     * that is only waiting. sherpa-onnx cannot abort a decode: a lock stops it at the next piece
     * (within about 20 s of audio) and refuses every request made before the unlock; a trim lets
     * it and the queued notes finish and frees the model when the queue drains.
     */
    private val session: TranscriptionSession by lazy {
        val slot = modelSlot
        val engine = qwenEngine
        slot?.register(SlotOwner.Normal) { engine.release() }
        TranscriptionSession.forApp(engine, voicePrefs, container.storageSeal, slot, lock = engine.lockState).also { session ->
            ModelReleaseHooks.forAppEngine(
                state = container.keys.sealedLocalState,
                addTrimListener = { listener -> (container.appContext as? ShroudApplication)?.addOnTrimMemoryListener(listener) },
                engine = engine,
                session = session,
                scope = releaseScope,
            )
        }
    }

    private val transcriber: VoiceTranscriber by lazy {
        VoiceTranscriber(
            session = session,
            language = language,
            memory = languageMemory,
            nativeLoaded = { SherpaNative.isLoadable },
            decode = { bytes, mime -> AudioPcmDecoder.decodeMono16k(bytes, mime) },
        )
    }

    private val testScope by lazy { CoroutineScope(SupervisorJob() + Dispatchers.Default) }

    /**
     * Debug-only: runs a test model (Qwen3-ASR, or Whisper) on a voice note beside the normal
     * transcript. Null in release builds. Its session shares [modelSlot] with the normal one; its
     * Qwen engine is a second instance (`sherpa-qwen3-test`) that never downloads and keeps its own
     * ready marker. The coordinator is handed no store, no sharing and no language history, so a
     * test transcript stays in its own memory. It frees its model on memory trim and when chats lock.
     */
    val testTranscription: TestTranscription? by lazy {
        if (!BuildConfig.DEBUG) return@lazy null
        val slot = modelSlot
        val state = container.keys.sealedLocalState
        val coordinator = TestTranscription(
            prefs = voicePrefs,
            seal = container.storageSeal,
            newSession = { engine ->
                TranscriptionSession(
                    engine, voicePrefs, container.storageSeal,
                    modelKey = TestTranscription.MODEL_KEY, slot = slot, slotOwner = SlotOwner.Test,
                )
            },
            // Stops on the chat lock as the app's engine does; the coordinator frees it and clears its results.
            qwenEngine = {
                SherpaQwenEngine.forTestPath(
                    qwenModels,
                    QwenLoadInFlight(voicePrefs, container.storageSeal, QwenLoadInFlight.TEST_KEY),
                    ::availableMemory,
                ).also { ModelReleaseHooks.forTestEngine(state, it) }
            },
            whisperTestEngine = { WhisperCppEngine(models = whisperModels, state = state, id = TEST_WHISPER_ENGINE_ID) },
            qwenInstalled = qwenModels::isInstalled,
            whisperInstalled = { id -> whisperModels.isInstalled(WhisperModelFile.forTestModel(id)) },
            decode = { bytes -> withContext(Dispatchers.Default) { AudioPcmDecoder.decodeMono16k(bytes) } },
            clean = VoiceTranscript::cleaned,
            pinnedLanguage = language::pinnedLanguage,
            peakMemoryBytes = ProcessMemory::peakRssBytes,
            // Its false (refused by the kernel) leaves a process-lifetime peak; the result's KDoc says so.
            resetPeakMemory = { ProcessMemory.resetPeak() },
            clock = System::nanoTime,
            scope = testScope,
            slot = slot,
        )
        // `evict`, not `release`: a failure to free the test model must not fail the normal
        // transcription whose turn triggered the eviction.
        slot?.register(SlotOwner.Test) { coordinator.evict() }
        (container.appContext as? ShroudApplication)?.addOnTrimMemoryListener { level ->
            if (level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) coordinator.releaseInBackground()
        }
        state.addListener(object : SealedLocalState.Listener {
            override fun onUnlock(historyKey: ByteArray) = Unit
            override fun onLock() = coordinator.onAppLocked()
        })
        coordinator
    }

    /**
     * Debug-only: the language a test run on a note in [conversationId] tells the test model
     * ([TestLanguageHint.forRun]), or null to let it detect. Read from the same sources as the
     * normal request: the pin, this chat's language history (read only; empty while locked) and
     * the device's languages. Null with no test coordinator (a release build) or with the
     * Developer switch off. Worked out here, by the caller's side, so the coordinator never holds
     * the language history.
     */
    fun testLanguageHint(conversationId: UUID?): String? {
        val test = testTranscription ?: return null
        return TestLanguageHint.forRun(
            enabled = test.languageHintEnabled.value,
            pinned = language.pinnedLanguage(),
            chatHistory = languageMemory.history(conversationId),
            deviceLanguages = language.deviceLanguages(),
        )
    }

    /** The P7 benchmark (speed and memory of each model on this device), for the instrumented test and diagnostics. */
    val benchmark: TranscriptionBenchmark by lazy { TranscriptionBenchmark(container.appContext, whisperModels) }

    /**
     * The system's free-memory figures (`ActivityManager.getMemoryInfo`), read by the Qwen engines on
     * their own thread right before a load. Null when the system service cannot be asked: an unknown
     * reading, which allows the load.
     */
    private fun availableMemory(): MemoryReading? = try {
        val manager = container.appContext.getSystemService(ActivityManager::class.java)
        if (manager == null) {
            null
        } else {
            val info = ActivityManager.MemoryInfo()
            manager.getMemoryInfo(info)
            MemoryReading(availableBytes = info.availMem, thresholdBytes = info.threshold, lowMemory = info.lowMemory)
        }
    } catch (_: RuntimeException) {
        null
    }

    /** Free space for a model download, counting cache files the system would clear for it. */
    @SuppressLint("UsableSpace") // the fallback only, when the volume has no StorageManager UUID
    private fun allocatableBytes(directory: File): Long = try {
        val storage = container.appContext.getSystemService(StorageManager::class.java)
        storage.getAllocatableBytes(storage.getUuidForPath(directory))
    } catch (_: IOException) {
        directory.usableSpace
    }

    private companion object {
        /** The second Whisper instance's engine id; its ready marker is apart from the normal engine's. */
        const val TEST_WHISPER_ENGINE_ID = "whispercpp-test"
    }
}
