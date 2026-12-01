package de.corespace.shroud.di

import android.annotation.SuppressLint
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
import de.corespace.shroud.core.transcription.ProcessMemory
import de.corespace.shroud.core.transcription.QwenEngineProvider
import de.corespace.shroud.core.transcription.QwenModelStore
import de.corespace.shroud.core.transcription.TranscriptionBenchmark
import de.corespace.shroud.core.transcription.TranscriptionLanguage
import de.corespace.shroud.core.transcription.SlotOwner
import de.corespace.shroud.core.transcription.TestLanguageHint
import de.corespace.shroud.core.transcription.TranscriptionLanguageMemory
import de.corespace.shroud.core.transcription.TranscriptionModelSlot
import de.corespace.shroud.core.transcription.TranscriptionSession
import de.corespace.shroud.core.transcription.VoiceTranscriber
import de.corespace.shroud.core.transcription.VoiceTranscript
import de.corespace.shroud.core.transcription.VoiceTranscription
import de.corespace.shroud.core.transcription.WhisperCppEngine
import de.corespace.shroud.core.transcription.WhisperModelFile
import de.corespace.shroud.core.transcription.WhisperModelStore
import de.corespace.shroud.core.transcription.WhisperNative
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
 * W2-INT published, built on [whisperModels] and `WhisperContext`.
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
     * Qwen3-ASR weights (debug test engine) in `noBackupFilesDir/qwen3-asr`: public files, kept
     * across Log Out, downloaded through the same client and free-space check as [whisperModels].
     */
    val qwenModels: QwenModelStore by lazy {
        QwenModelStore(
            directory = File(container.appContext.noBackupFilesDir, QwenModelStore.DIRECTORY),
            downloader = PinnedFileDownloader(container.net.http, ::allocatableBytes),
        )
    }

    /**
     * Debug-only: Settings › Developer's Qwen download, kept here so it outlives the screen and
     * cannot be started twice. Selects a model only after its install succeeded. Not touched in a
     * release build.
     */
    val qwenDownloads: QwenDownloads by lazy {
        QwenDownloads(
            install = { id, progress -> qwenModels.install(id, progress) },
            deleteAll = qwenModels::deleteAll,
            scope = testScope,
            selection = { testTranscription?.selectedModel?.value },
            isInstalled = qwenModels::isInstalled,
        )
    }

    /**
     * Voice-note transcription for the composer and the bubbles (plan §1.7.13 `VoiceTranscription`).
     * Built on [whisperModels] and [WhisperCppEngine]. [VoiceTranscription.Unavailable] stays the
     * fallback object; this is never that object. The native library missing makes [VoiceTranscription.isAvailable]
     * false and [VoiceTranscriber.transcribe] fail, without downloading a model.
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

    /**
     * The loaded whisper context. Released when chats lock (the engine's own listener) and when
     * the process is backgrounded, so the weights are not held for a phone that is only waiting.
     */
    private val whisperEngine: WhisperCppEngine by lazy {
        val engine = WhisperCppEngine(models = whisperModels, state = container.keys.sealedLocalState)
        (container.appContext as? ShroudApplication)?.addOnTrimMemoryListener { level ->
            if (level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) engine.releaseWeights()
        }
        engine
    }

    /**
     * Keeps Whisper and the debug-only test model from being loaded together. Null in release
     * builds, where the session runs without a slot. Normal's evictor is [WhisperCppEngine.release],
     * which aborts a run in progress; that is safe here only because the slot runs an evictor
     * when no normal decode is running.
     */
    val modelSlot: TranscriptionModelSlot? by lazy {
        if (BuildConfig.DEBUG) TranscriptionModelSlot() else null
    }

    private val session: TranscriptionSession by lazy {
        val slot = modelSlot
        slot?.register(SlotOwner.Normal) { whisperEngine.release() }
        TranscriptionSession(
            whisperEngine,
            voicePrefs,
            container.storageSeal,
            slot = slot,
            slotOwner = SlotOwner.Normal,
        )
    }

    private val transcriber: VoiceTranscriber by lazy {
        VoiceTranscriber(
            session = session,
            language = language,
            memory = languageMemory,
            nativeLoaded = WhisperNative.isLoaded,
            decode = { bytes, mime -> AudioPcmDecoder.decodeMono16k(bytes, mime) },
        )
    }

    private val testScope by lazy { CoroutineScope(SupervisorJob() + Dispatchers.Default) }

    /**
     * Debug-only: runs a test model (Qwen3-ASR, or a second Whisper) on a voice note beside the
     * normal transcript. Null in release builds. Its session shares [modelSlot] with the normal
     * one; the coordinator is handed no store, no sharing and no language history, so a test
     * transcript stays in its own memory. It frees its model on memory trim and when chats lock.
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
            qwenEngine = { QwenEngineProvider.create(qwenModels) },
            whisperTestEngine = { WhisperCppEngine(models = whisperModels, state = state, id = TEST_WHISPER_ENGINE_ID) },
            qwenInstalled = qwenModels::isInstalled,
            whisperInstalled = { id -> whisperModels.isInstalled(WhisperModelFile.forId(id.raw) ?: WhisperModelFile.DEFAULT) },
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
