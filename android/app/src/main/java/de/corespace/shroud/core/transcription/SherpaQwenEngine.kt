package de.corespace.shroud.core.transcription

import com.k2fsa.sherpa.onnx.OfflineModelConfig
import com.k2fsa.sherpa.onnx.OfflineQwen3AsrModelConfig
import com.k2fsa.sherpa.onnx.OfflineRecognizer
import com.k2fsa.sherpa.onnx.OfflineRecognizerConfig
import com.k2fsa.sherpa.onnx.SileroVadModelConfig
import com.k2fsa.sherpa.onnx.Vad
import com.k2fsa.sherpa.onnx.VadModelConfig
import de.corespace.shroud.core.transcription.test.TestTranscription
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.File
import java.util.concurrent.Executors

/**
 * Qwen3-ASR through sherpa-onnx behind [TranscriptionEngine] (design doc
 * `2026-11-30-qwen3-asr-test-engine-design.md`, "Engine"). sherpa-onnx ships in every build; its
 * classes are kept from R8 by name (`proguard-rules.pro`), because its native code reads them so.
 *
 * Qwen3-ASR takes a bounded input (`maxTotalLen` 512 tokens for prompt, audio and text). sherpa-onnx's
 * Silero VAD, fed one [VAD_WINDOW_SIZE] window at a time, finds the speech in a note and cuts it at
 * pauses; neighbouring speech segments are packed into stretches of at most [MAX_SEGMENT_SECONDS]
 * ([QwenSegments.pack]), and each stretch is cut from the note's audio with the pauses in it and
 * decoded on its own stream, so the model hears whole passages cut at pauses. (The VAD was once fed
 * a second at a time; it then ORs the windows of each call and finds almost no pauses, so it gave
 * 25–35 s segments that were cut blindly every 20 s, often mid-word.) Each text is cleaned of a
 * prompt header the model can leak ([QwenOutput]) and the texts are joined ([QwenTranscriptJoin]). The
 * request's language, when Qwen3-ASR knows it, goes in as the per-stream `language` option
 * ([QwenLanguage]) and comes back as the output's language; otherwise the model detects per stretch
 * and the output names none. The app's request carries the user's pin only; the debug test
 * coordinator fills it with its caller's hint ([TestLanguageHint]: the pin, else the chat's usual
 * language, else the phone's). sherpa-onnx does not report the detected language, nor any
 * language probability.
 *
 * Two instances exist: the app's ([forApp], id [ENGINE_ID]), whose [prepare] downloads a missing
 * model through [QwenModelFiles.install] as `WhisperCppEngine` does through `WhisperModelStore`, and
 * in debug builds the Developer screen's ([forTestPath], id [TEST_ENGINE_ID]), which never
 * downloads and keeps its own ready marker. Every sherpa object holds native memory and is freed
 * explicitly; all sherpa calls run on one thread per instance (`shroud-qwen`), one decode at a
 * time. Audio and text stay in memory and are never logged. Both instances stop on the chat lock
 * ([abortForLock]) within one piece of at most [MAX_SEGMENT_SECONDS] and load nothing until a
 * request made after the unlock ([EngineLockState]).
 *
 * A native load that needs more memory than the phone has does not fail: Android kills the process
 * (or ONNX Runtime aborts) with no callback, which would lose a recording in progress. So [prepare]
 * and [transcribe] load only when [QwenLoadSafety.allowsLoad] passes for [memory]'s reading, and
 * with [loadInFlight] they remember a load that ended the process and do not load again until the
 * user asks ([retryFailedLoad]); both refusals end as [loadFailure]. [download] fetches the files
 * without loading anything: the app's record-start prefetch uses it, so a recording never runs
 * beside a load the user did not ask for.
 *
 * @param id the engine id, also the suffix of its ready marker `transcription.<id>.ready`.
 * @param downloadsMissingModel whether [prepare] fetches a missing model (the app's instance) or
 *   answers [TranscriptionEngineError.ModelUnavailable] (the test instance).
 * @param loadFailure the sentence shown when the files are there but the model cannot be loaded
 *   (sherpa-onnx refuses them, too little memory, or an earlier load ended the process): the app's
 *   [TranscriptionEngineError.COULD_NOT_LOAD], or the test panel's [TestTranscription.COULD_NOT_LOAD].
 * @param lockState what the chat lock allows ([abortForLock], [allowAfterUnlock]); the app's
 *   session reads the same instance to refuse requests made before a lock.
 * @param loader builds the loaded model; null is sherpa-onnx. Unit tests pass a fake [QwenRuntime].
 * @param loadInFlight this instance's "a load is running" flag ([QwenLoadInFlight.APP_KEY] or
 *   [QwenLoadInFlight.TEST_KEY]), or null to keep none (device tests). One instance per key per process.
 * @param memory the system's free-memory reading, asked on the engine's thread right before each load.
 */
class SherpaQwenEngine internal constructor(
    private val store: QwenModelFiles,
    private val dispatcher: CoroutineDispatcher,
    override val id: String = ENGINE_ID,
    internal val downloadsMissingModel: Boolean = false,
    private val loadFailure: String = TestTranscription.COULD_NOT_LOAD,
    val lockState: EngineLockState = EngineLockState(),
    private val loader: ((TranscriptionModelId) -> QwenRuntime)? = null,
    private val loadInFlight: QwenLoadInFlight? = null,
    private val memory: AvailableMemory = AvailableMemory { null },
) : TranscriptionEngine {

    /** An engine on its own `shroud-qwen` thread that never downloads (the device tests' engine). */
    constructor(store: QwenModelFiles) : this(store, qwenDispatcher())

    /** The recogniser and VAD in memory; touched only on [dispatcher]'s one thread. */
    private var loaded: QwenRuntime? = null

    /** The model the last [prepare] asked for; [transcribe] loads it again after [release]. Same thread. */
    private var prepared: TranscriptionModelId? = null

    /**
     * Whether a load of an earlier process ended it: [loadInFlight] read at this instance's first
     * load (so on the engine's thread, never at app start), null until then. Within this process the
     * flag is only set while this instance's own load runs, so it is not read again; only
     * [retryFailedLoad] turns this back to false. Same thread.
     */
    private var earlierLoadEndedProcess: Boolean? = null

    /**
     * True from [retryFailedLoad] until the next load or the end of the next [transcribe]: the run
     * the user asked for loads without the memory check ([QwenLoadSafety.allowsLoad]), so a phone
     * the rule misjudges can still transcribe on a tap. An automatic run never sets it. Same thread.
     */
    private var userAskedForNextLoad = false

    /**
     * Downloads [model] when it is missing and this instance [downloadsMissingModel] (reporting the
     * download's 0…1 to [progress]), then loads it, first freeing a different one that is loaded.
     * Answers [TranscriptionEngineError.ModelUnavailable] for a Whisper model, for a failed
     * download, and on an instance that does not download when any of [model]'s files or the VAD
     * is missing — all checked before any native object is built, because a native constructor
     * can abort the process on a missing file —, [TranscriptionEngineError.NoSpace] when the phone
     * has too little free space for the download, [TranscriptionEngineError.Failed] with
     * [loadFailure] when the files are there but sherpa-onnx cannot build the model from them, and
     * [TranscriptionEngineError.Unavailable] when the native library cannot load. A cancelled
     * caller cancels the download. [progress] hears only the download: an installed model loads
     * without a word, so the bubble and Settings do not flash "100%" on a cold load.
     *
     * While the chats are locked ([abortForLock]) it refuses with [lockedOut] and loads nothing; a
     * lock that lands during the load frees the model again before this returns. The load itself is
     * refused with [loadFailure], building nothing, when the phone reports too little memory or an
     * earlier load ended the process ([load]).
     */
    override suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)?) {
        if (model.family != TranscriptionModelFamily.Qwen3) throw TranscriptionEngineError.ModelUnavailable()
        val ticket = lockState.ticket()
        if (!lockState.admits(ticket)) throw lockedOut()
        ensureInstalled(model, store, downloadsMissingModel, progress)
        withContext(dispatcher) {
            try {
                if (!lockState.admits(ticket)) throw lockedOut()
                // Recorded first: after a failed load, transcribe retries this model, not the one before.
                prepared = model
                if (loaded?.model != model) {
                    freeLoaded()
                    loaded = load(model)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: TranscriptionEngineError) {
                throw e
            } catch (_: Exception) {
                throw TranscriptionEngineError.Failed(TranscriptionEngineError.FAILED)
            } finally {
                if (!lockState.admits(ticket)) freeLoaded()
            }
        }
    }

    /**
     * [prepare]'s download without the load: makes sure [model]'s files and the VAD are on disk
     * ([ensureInstalled]: downloads them on an instance that [downloadsMissingModel], reporting only a
     * real download to [progress]), and builds nothing. The same refusals as [prepare]'s download —
     * a Whisper model, the chat lock, a failed download, no space. The app's record-start prefetch
     * calls this, so starting a recording never loads the model; the first transcription does.
     */
    override suspend fun download(model: TranscriptionModelId, progress: ((Double) -> Unit)?) {
        if (model.family != TranscriptionModelFamily.Qwen3) throw TranscriptionEngineError.ModelUnavailable()
        val ticket = lockState.ticket()
        if (!lockState.admits(ticket)) throw lockedOut()
        ensureInstalled(model, store, downloadsMissingModel, progress)
    }

    /**
     * The user asked for this run (a tap on Transcribe, a test run from the menu): forgets that an
     * earlier load ended the process, clearing [loadInFlight], so the next load is tried once more,
     * and lets that one load skip the memory check ([userAskedForNextLoad]): the rule's numbers are
     * estimates, and a tap must not be refused on a phone that could hold the model. If that load
     * ends the process, the flag it set stays and automatic runs are refused until the next tap.
     * Runs on the engine's thread.
     */
    override suspend fun retryFailedLoad() = withContext(dispatcher) {
        loadInFlight?.clear()
        earlierLoadEndedProcess = false
        userAskedForNextLoad = true
    }

    /**
     * Finds the speech in [pcm16k] with the VAD and decodes it in packed stretches. No speech at all
     * gives an empty text, not an error. Loads the last prepared model again when [release] freed it;
     * [TranscriptionEngineError.ModelUnavailable] when nothing was ever prepared. A cancelled
     * caller stops after the piece being decoded; the native stream and VAD state are freed
     * either way.
     *
     * A chat lock ([abortForLock]) stops it the same way, at the next check: about once a second of
     * audio while the VAD is fed, and before each piece of at most [MAX_SEGMENT_SECONDS]. The piece
     * in the native call when the chats lock finishes first (a native decode cannot be
     * interrupted), its stream is freed, the VAD is reset, then the model is freed here on the
     * engine's thread and the run fails with [lockedOut]. So a lock takes effect within one piece —
     * at most about 20 s of audio's worth of decoding, a few seconds — not instantly. A call that
     * starts while locked refuses before it loads anything. The note's samples and the partial
     * texts live only in this call's locals; nothing of them is kept in the engine's fields.
     */
    override suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest): TranscriptionOutput =
        withContext(dispatcher) {
            val ticket = lockState.ticket()
            try {
                checkGoing(ticket)
                val live = loaded ?: (prepared ?: throw TranscriptionEngineError.ModelUnavailable())
                    .let(::load).also { loaded = it }
                val language = QwenLanguage.name(request.language)
                val text = QwenTranscriptJoin.join(segmentAndDecode(live, pcm16k, language, ticket))
                TranscriptionOutput(
                    text = text,
                    language = request.language.takeIf { language != null },
                    confidence = NO_CONFIDENCE,
                    languageProbability = null,
                )
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: TranscriptionEngineError) {
                throw e
            } catch (_: Exception) {
                throw TranscriptionEngineError.Failed(TranscriptionEngineError.FAILED)
            } finally {
                // The user's request ends with this run, whether or not it needed a load.
                userAskedForNextLoad = false
                // Locked during this run: the model goes now, not after whatever is queued behind it.
                if (!lockState.admits(ticket)) freeLoaded()
            }
        }

    /**
     * Frees the recogniser and the VAD. The files stay; the next [transcribe] loads the last
     * prepared model again (unless the chats are locked). Waits for a decode in progress to finish
     * (sherpa-onnx has no abort); [abortForLock] is what makes that decode stop early.
     */
    override suspend fun release() = withContext(dispatcher) { freeLoaded() }

    /**
     * The chats locked. Non-suspending and thread-safe, for the lock listener on the main thread:
     * sets [lockState]'s flag, so a decode in progress stops at its next check (see [transcribe])
     * and frees the model, and neither [prepare] nor [transcribe] loads or decodes again for a
     * request made before [allowAfterUnlock]. Under Whisper the lock closed the context and the
     * decode aborted at once; sherpa-onnx cannot abort a decode, hence the checks.
     */
    fun abortForLock() = lockState.lock()

    /**
     * The chats unlocked (the lock listener's `onUnlock`): requests made from now on may load and
     * decode again. Requests made before or during the lock stay refused ([EngineLockState]).
     */
    fun allowAfterUnlock() = lockState.unlock()

    /** Runs on [dispatcher]. Throws on a cancelled caller, and [lockedOut] once the chats locked after [ticket]. */
    private suspend fun checkGoing(ticket: Long) {
        currentCoroutineContext().ensureActive()
        if (!lockState.admits(ticket)) throw lockedOut()
    }

    /**
     * Runs on [dispatcher]. Finds the speech in [pcm16k], packs neighbouring speech into stretches of
     * at most [MAX_SEGMENT_SECONDS] ([QwenSegments.pack]) and decodes each stretch, cut from
     * [pcm16k] with its pauses, as one piece, so the model hears sentences in context. A stretch
     * still over the cap (one long VAD segment) is cut into equal pieces ([QwenSegments.split]).
     * Each piece's text is cleaned of a leaked prompt header ([QwenOutput.text]). Checks for
     * cancellation and the chat lock ([checkGoing]) before each piece.
     */
    private suspend fun segmentAndDecode(live: QwenRuntime, pcm16k: FloatArray, language: String?, ticket: Long): List<String> {
        val parts = ArrayList<String>()
        for (stretch in QwenSegments.pack(findSpeech(live, pcm16k, ticket), MAX_SEGMENT_SAMPLES)) {
            val length = stretch.last + 1 - stretch.first
            for (piece in QwenSegments.split(length, MAX_SEGMENT_SAMPLES)) {
                checkGoing(ticket)
                val samples = pcm16k.copyOfRange(stretch.first + piece.first, stretch.first + piece.last + 1)
                parts += QwenOutput.text(live.decode(samples, language))
            }
        }
        return parts
    }

    /**
     * Runs on [dispatcher]. Feeds [vad] one [VAD_WINDOW_SIZE] window at a time, as sherpa-onnx's
     * own examples do, and returns every speech segment it finds as a range of sample indices into
     * [pcm16k], in order. A larger chunk is judged as speech if any of its windows is, so pauses
     * inside it are missed. A last partial window is fed as it is: `flush` emits the samples still
     * waiting for a full window (sherpa-onnx 2.0.2 "Fix VAD Flush dropping samples that wait for a
     * full window"; checked on 2.0.3, the last segment ends at the last sample). Checks for
     * cancellation and the chat lock ([checkGoing]) about once a second of audio
     * ([CANCEL_CHECK_WINDOWS]), not every window. The VAD only finds speech here; what is decoded
     * together is [QwenSegments.pack]'s choice.
     */
    private suspend fun findSpeech(vad: QwenRuntime, pcm16k: FloatArray, ticket: Long): List<IntRange> {
        val speech = ArrayList<IntRange>()
        vad.resetVad()
        try {
            var offset = 0
            var windows = 0
            while (offset < pcm16k.size) {
                if (windows++ % CANCEL_CHECK_WINDOWS == 0) checkGoing(ticket)
                val end = minOf(offset + VAD_WINDOW_SIZE, pcm16k.size)
                vad.acceptWindow(pcm16k.copyOfRange(offset, end))
                offset = end
                collect(vad, pcm16k.size, speech)
            }
            vad.flushVad()
            collect(vad, pcm16k.size, speech)
        } finally {
            // Drops buffered audio and queued segments, so nothing of this note outlives the call.
            vad.resetVad()
        }
        return speech
    }

    /**
     * Pops every segment the VAD has finished into [speech] as `start until start + samples.size`.
     * `SpeechSegment.start` is the segment's first sample counted from the first sample fed since the
     * last `reset()` (checked against sherpa-onnx 2.0.3: the segment's samples equal the fed audio
     * at that index). Clamped to `0..size` anyway; an empty range is dropped.
     */
    private fun collect(vad: QwenRuntime, size: Int, speech: MutableList<IntRange>) {
        while (true) {
            val (first, samples) = vad.popSegment() ?: return
            val start = first.coerceIn(0L, size.toLong())
            val end = (first + samples).coerceIn(start, size.toLong())
            if (end > start) speech += start.toInt() until end.toInt()
        }
    }

    /**
     * Runs on [dispatcher]. Checks the files; refuses with [couldNotLoad], building nothing, when an
     * earlier process ended during a load ([earlierLoadEndedProcess], decided at the first load) or
     * the phone has too little memory ([QwenLoadSafety.allowsLoad]; skipped once for a run the user
     * asked for, [userAskedForNextLoad]); then sets [loadInFlight], builds
     * the model with [loader] (tests) or sherpa-onnx ([loadNative]) and clears the flag when the build
     * returns or throws. A refusal leaves the flag as it was.
     */
    private fun load(model: TranscriptionModelId): QwenRuntime {
        // Checked again here: the files may have been deleted since prepare.
        if (!store.isInstalled(model)) throw TranscriptionEngineError.ModelUnavailable()
        val flag = loadInFlight
        if (flag != null) {
            val ended = earlierLoadEndedProcess ?: flag.isSet().also { earlierLoadEndedProcess = it }
            if (ended) throw couldNotLoad()
        }
        val userAsked = userAskedForNextLoad
        userAskedForNextLoad = false
        if (!userAsked && !QwenLoadSafety.allowsLoad(readMemory(), model)) throw couldNotLoad()
        flag?.mark()
        try {
            return loader?.invoke(model) ?: loadNative(model)
        } finally {
            flag?.clear()
        }
    }

    /** [memory]'s reading; a reader that throws is an unknown reading, which allows the load. */
    private fun readMemory(): MemoryReading? = try {
        memory.read()
    } catch (_: RuntimeException) {
        null
    }

    /** Runs on [dispatcher]. Builds the recogniser, then the VAD; frees the recogniser if the VAD fails. */
    private fun loadNative(model: TranscriptionModelId): QwenRuntime {
        val folder = store.directory(model)
        val recognizer = try {
            OfflineRecognizer(assetManager = null, config = recognizerConfig(folder))
        } catch (_: LinkageError) {
            throw TranscriptionEngineError.Unavailable()
        } catch (_: IllegalArgumentException) {
            // sherpa-onnx's `require(ptr != 0L)`: the files are there but could not be loaded.
            throw couldNotLoad()
        }
        val vad = try {
            Vad(assetManager = null, config = vadConfig(store.vadFile()))
        } catch (e: Throwable) {
            recognizer.release()
            throw when (e) {
                is LinkageError -> TranscriptionEngineError.Unavailable()
                is IllegalArgumentException -> couldNotLoad()
                else -> e
            }
        }
        return NativeQwenRuntime(model, recognizer, vad)
    }

    /**
     * An installed model that could not be loaded: sherpa-onnx refused to build it, the phone has
     * too little memory, or an earlier load ended the process. Not
     * [TranscriptionEngineError.ModelUnavailable], whose sentence blames the connection; the bubble
     * or the test panel shows [loadFailure] as it is.
     */
    private fun couldNotLoad() = TranscriptionEngineError.Failed(loadFailure)

    /**
     * What a run stopped or refused by the chat lock ends with: the generic failure, as a lock-abort
     * ended under Whisper. The bubble shows it as a passing toast and folds back to a plain "→A",
     * so after the unlock the note can simply be transcribed again; the debug test panel was
     * already cleared by the lock. No audio, path or text in it.
     */
    private fun lockedOut() = TranscriptionEngineError.Failed(TranscriptionEngineError.FAILED)

    /** Runs on [dispatcher]. */
    private fun freeLoaded() {
        val old = loaded ?: return
        loaded = null
        old.release()
    }

    /** sherpa-onnx's recogniser and the VAD that segments its input. Every call on the engine's one thread. */
    private class NativeQwenRuntime(
        override val model: TranscriptionModelId,
        private val recognizer: OfflineRecognizer,
        private val vad: Vad,
    ) : QwenRuntime {
        override fun resetVad() = vad.reset()

        override fun acceptWindow(samples: FloatArray) = vad.acceptWaveform(samples)

        override fun flushVad() = vad.flush()

        override fun popSegment(): Pair<Long, Int>? {
            if (vad.empty()) return null
            val segment = vad.front()
            vad.pop()
            return segment.start to segment.samples.size
        }

        /** One piece of audio on its own stream; the stream is freed before this returns. */
        override fun decode(samples: FloatArray, language: String?): String {
            val stream = recognizer.createStream()
            try {
                if (language != null) stream.setOption(LANGUAGE_OPTION, language)
                stream.acceptWaveform(samples, SAMPLE_RATE)
                recognizer.decode(stream)
                return recognizer.getResult(stream).text
            } finally {
                stream.release()
            }
        }

        override fun release() {
            vad.release()
            recognizer.release()
        }
    }

    companion object {
        /** The app's instance; its ready marker is `transcription.sherpa-qwen3.ready`. */
        const val ENGINE_ID = "sherpa-qwen3"

        /** The debug Developer screen's instance, apart from the app's so a test run cannot mark the app's model ready. */
        const val TEST_ENGINE_ID = "sherpa-qwen3-test"

        /**
         * The app's engine: id [ENGINE_ID], downloads a missing model in [prepare] and [download]; a
         * load it cannot make is [TranscriptionEngineError.COULD_NOT_LOAD]. [loadInFlight] is keyed
         * [QwenLoadInFlight.APP_KEY].
         */
        fun forApp(store: QwenModelFiles, loadInFlight: QwenLoadInFlight?, memory: AvailableMemory) = SherpaQwenEngine(
            store, qwenDispatcher(), ENGINE_ID, downloadsMissingModel = true,
            loadFailure = TranscriptionEngineError.COULD_NOT_LOAD,
            loadInFlight = loadInFlight,
            memory = memory,
        )

        /**
         * The debug test path's engine: id [TEST_ENGINE_ID], never downloads (a missing model is "not
         * downloaded"); a load it cannot make is [TestTranscription.COULD_NOT_LOAD]. [loadInFlight] is
         * keyed [QwenLoadInFlight.TEST_KEY].
         */
        fun forTestPath(store: QwenModelFiles, loadInFlight: QwenLoadInFlight?, memory: AvailableMemory) = SherpaQwenEngine(
            store, qwenDispatcher(), TEST_ENGINE_ID, downloadsMissingModel = false,
            loadFailure = TestTranscription.COULD_NOT_LOAD,
            loadInFlight = loadInFlight,
            memory = memory,
        )

        /**
         * Makes sure [model]'s files and the VAD are on disk before anything native is built: nothing
         * to do when they are; otherwise [QwenModelFiles.install] when [downloads], forwarding its
         * 0…1 to [progress]. Too little free space ([ModelFailureKind.NoSpace]) is
         * [TranscriptionEngineError.NoSpace], whose sentence says so; any other download failure
         * becomes [TranscriptionEngineError.ModelUnavailable] (its sentence asks to check the
         * connection), and a cancellation passes through. Without [downloads], a missing model is
         * [TranscriptionEngineError.ModelUnavailable] at once and nothing is fetched.
         */
        internal suspend fun ensureInstalled(
            model: TranscriptionModelId,
            store: QwenModelFiles,
            downloads: Boolean,
            progress: ((Double) -> Unit)?,
        ) {
            if (store.isInstalled(model)) return
            if (!downloads) throw TranscriptionEngineError.ModelUnavailable()
            try {
                store.install(model) { fraction -> progress?.invoke(fraction) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: WhisperModelException) {
                throw if (e.kind == ModelFailureKind.NoSpace) TranscriptionEngineError.NoSpace() else TranscriptionEngineError.ModelUnavailable()
            } catch (_: Exception) {
                throw TranscriptionEngineError.ModelUnavailable()
            }
            if (!store.isInstalled(model)) throw TranscriptionEngineError.ModelUnavailable()
        }

        /**
         * Longest stretch of audio decoded at once: the cap [QwenSegments.pack] packs speech up to.
         * Measured: complete text up to 26 s; 20 s (260 audio tokens of the 512) leaves room.
         */
        const val MAX_SEGMENT_SECONDS = 20f

        /**
         * The VAD's `maxSpeechDuration`. It is a soft limit: past it the detector only raises its
         * threshold to encourage a cut, so a segment can run a few seconds longer. Kept below
         * [MAX_SEGMENT_SECONDS] so that such a late cut still lands inside the cap, and unbroken
         * speech is cut where the VAD finds a dip instead of blindly by [QwenSegments.split].
         */
        const val VAD_MAX_SPEECH_SECONDS = 15f

        /**
         * Silence that ends a VAD speech segment. The VAD only finds speech; it no longer decides
         * what is decoded together, since neighbouring segments are packed into stretches of up to
         * [MAX_SEGMENT_SECONDS] with their pauses. The library's 0.25 s splits speech too often.
         */
        const val MIN_SILENCE_SECONDS = 0.5f

        /** sherpa-onnx `numThreads` for the recogniser. */
        const val THREADS = 4

        /** Qwen3-ASR's text budget per segment; the library's 128 cuts fast speech inside 20 s. */
        const val MAX_NEW_TOKENS = 256

        /** sherpa-onnx gives no confidence for Qwen3-ASR. [TranscriptionOutput.confidence] is not nullable, so 0. */
        const val NO_CONFIDENCE = 0.0

        private const val SAMPLE_RATE = 16_000
        /** Silero's window in samples (the library default, set explicitly); the VAD is fed one window per call. */
        const val VAD_WINDOW_SIZE = 512

        /** Windows fed between cancellation checks: about one second of audio. */
        private const val CANCEL_CHECK_WINDOWS = SAMPLE_RATE / VAD_WINDOW_SIZE
        private const val MAX_SEGMENT_SAMPLES = (MAX_SEGMENT_SECONDS * SAMPLE_RATE).toInt()
        private const val LANGUAGE_OPTION = "language"

        fun qwenDispatcher(): CoroutineDispatcher =
            Executors.newSingleThreadExecutor { runnable ->
                Thread(runnable, "shroud-qwen").apply { isDaemon = true }
            }.asCoroutineDispatcher()

        /** The model files under [folder], as `QwenModelStore` lays them out; `maxTotalLen` stays at the library's 512. */
        private fun recognizerConfig(folder: File) = OfflineRecognizerConfig(
            modelConfig = OfflineModelConfig(
                qwen3Asr = OfflineQwen3AsrModelConfig(
                    convFrontend = File(folder, "conv_frontend.onnx").path,
                    encoder = File(folder, "encoder.int8.onnx").path,
                    decoder = File(folder, "decoder.int8.onnx").path,
                    tokenizer = File(folder, "tokenizer").path,
                    maxNewTokens = MAX_NEW_TOKENS,
                ),
                tokens = "",
                numThreads = THREADS,
            ),
        )

        /** Silero with [VAD_MAX_SPEECH_SECONDS]; the library's default `maxSpeechDuration` is 5 s. */
        private fun vadConfig(model: File) = VadModelConfig(
            sileroVadModelConfig = SileroVadModelConfig(
                model = model.path,
                windowSize = VAD_WINDOW_SIZE,
                maxSpeechDuration = VAD_MAX_SPEECH_SECONDS,
                minSilenceDuration = MIN_SILENCE_SECONDS,
            ),
            sampleRate = SAMPLE_RATE,
            numThreads = 1,
        )
    }
}
