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
 * time. Audio and text stay in memory and are never logged.
 *
 * @param id the engine id, also the suffix of its ready marker `transcription.<id>.ready`.
 * @param downloadsMissingModel whether [prepare] fetches a missing model (the app's instance) or
 *   answers [TranscriptionEngineError.ModelUnavailable] (the test instance).
 * @param loadFailure the sentence shown when the files are there but sherpa-onnx cannot build the
 *   model from them: the app's generic failure, or the test panel's [TestTranscription.COULD_NOT_LOAD].
 */
class SherpaQwenEngine internal constructor(
    private val store: QwenModelFiles,
    private val dispatcher: CoroutineDispatcher,
    override val id: String = ENGINE_ID,
    internal val downloadsMissingModel: Boolean = false,
    private val loadFailure: String = TestTranscription.COULD_NOT_LOAD,
) : TranscriptionEngine {

    /** An engine on its own `shroud-qwen` thread that never downloads (the device tests' engine). */
    constructor(store: QwenModelFiles) : this(store, qwenDispatcher())

    /** The recogniser and VAD in memory; touched only on [dispatcher]'s one thread. */
    private var loaded: Loaded? = null

    /** The model the last [prepare] asked for; [transcribe] loads it again after [release]. Same thread. */
    private var prepared: TranscriptionModelId? = null

    /**
     * Downloads [model] when it is missing and this instance [downloadsMissingModel] (reporting the
     * download's 0…1 to [progress]), then loads it, first freeing a different one that is loaded.
     * Answers [TranscriptionEngineError.ModelUnavailable] for a Whisper model, for a failed
     * download, and on an instance that does not download when any of [model]'s files or the VAD
     * is missing — all checked before any native object is built, because a native constructor
     * can abort the process on a missing file —, [TranscriptionEngineError.Failed] with
     * [loadFailure] when the files are there but sherpa-onnx cannot build the model from them, and [TranscriptionEngineError.Unavailable] when the native library cannot
     * load. A cancelled caller cancels the download. [progress] gets 1.0 once the model is loaded.
     */
    override suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)?) {
        if (model.family != TranscriptionModelFamily.Qwen3) throw TranscriptionEngineError.ModelUnavailable()
        ensureInstalled(model, store, downloadsMissingModel, progress)
        withContext(dispatcher) {
            try {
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
            }
        }
        progress?.invoke(1.0)
    }

    /**
     * Finds the speech in [pcm16k] with the VAD and decodes it in packed stretches. No speech at all
     * gives an empty text, not an error. Loads the last prepared model again when [release] freed it;
     * [TranscriptionEngineError.ModelUnavailable] when nothing was ever prepared. A cancelled
     * caller stops after the piece being decoded; the native stream and VAD state are freed
     * either way.
     */
    override suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest): TranscriptionOutput =
        withContext(dispatcher) {
            try {
                currentCoroutineContext().ensureActive()
                val live = loaded ?: (prepared ?: throw TranscriptionEngineError.ModelUnavailable())
                    .let(::load).also { loaded = it }
                val language = QwenLanguage.name(request.language)
                val text = QwenTranscriptJoin.join(segmentAndDecode(live, pcm16k, language))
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
            }
        }

    /**
     * Frees the recogniser and the VAD. The files stay; the next [transcribe] loads the last
     * prepared model again. Waits for a decode in progress to finish (sherpa-onnx has no abort).
     */
    override suspend fun release() = withContext(dispatcher) { freeLoaded() }

    /**
     * Runs on [dispatcher]. Finds the speech in [pcm16k], packs neighbouring speech into stretches of
     * at most [MAX_SEGMENT_SECONDS] ([QwenSegments.pack]) and decodes each stretch, cut from
     * [pcm16k] with its pauses, as one piece, so the model hears sentences in context. A stretch
     * still over the cap (one long VAD segment) is cut into equal pieces ([QwenSegments.split]).
     * Each piece's text is cleaned of a leaked prompt header ([QwenOutput.text]). Checks for
     * cancellation before each piece.
     */
    private suspend fun segmentAndDecode(live: Loaded, pcm16k: FloatArray, language: String?): List<String> {
        val parts = ArrayList<String>()
        for (stretch in QwenSegments.pack(findSpeech(live.vad, pcm16k), MAX_SEGMENT_SAMPLES)) {
            val length = stretch.last + 1 - stretch.first
            for (piece in QwenSegments.split(length, MAX_SEGMENT_SAMPLES)) {
                currentCoroutineContext().ensureActive()
                val samples = pcm16k.copyOfRange(stretch.first + piece.first, stretch.first + piece.last + 1)
                parts += QwenOutput.text(decode(live.recognizer, samples, language))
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
     * cancellation about once a second of audio ([CANCEL_CHECK_WINDOWS]), not every window. The VAD
     * only finds speech here; what is decoded together is [QwenSegments.pack]'s choice.
     */
    private suspend fun findSpeech(vad: Vad, pcm16k: FloatArray): List<IntRange> {
        val speech = ArrayList<IntRange>()
        vad.reset()
        try {
            var offset = 0
            var windows = 0
            while (offset < pcm16k.size) {
                if (windows++ % CANCEL_CHECK_WINDOWS == 0) currentCoroutineContext().ensureActive()
                val end = minOf(offset + VAD_WINDOW_SIZE, pcm16k.size)
                vad.acceptWaveform(pcm16k.copyOfRange(offset, end))
                offset = end
                collect(vad, pcm16k.size, speech)
            }
            vad.flush()
            collect(vad, pcm16k.size, speech)
        } finally {
            // Drops buffered audio and queued segments, so nothing of this note outlives the call.
            vad.reset()
        }
        return speech
    }

    /**
     * Pops every segment the VAD has finished into [speech] as `start until start + samples.size`.
     * `SpeechSegment.start` is the segment's first sample counted from the first sample fed since the
     * last `reset()` (checked against sherpa-onnx 2.0.3: the segment's samples equal the fed audio
     * at that index). Clamped to `0..size` anyway; an empty range is dropped.
     */
    private fun collect(vad: Vad, size: Int, speech: MutableList<IntRange>) {
        while (!vad.empty()) {
            val segment = vad.front()
            vad.pop()
            val start = segment.start.coerceIn(0L, size.toLong())
            val end = (segment.start + segment.samples.size).coerceIn(start, size.toLong())
            if (end > start) speech += start.toInt() until end.toInt()
        }
    }

    /** One piece of audio on its own stream; the stream is freed before this returns. */
    private fun decode(recognizer: OfflineRecognizer, samples: FloatArray, language: String?): String {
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

    /** Runs on [dispatcher]. Builds the recogniser, then the VAD; frees the recogniser if the VAD fails. */
    private fun load(model: TranscriptionModelId): Loaded {
        // Checked again here: the files may have been deleted since prepare.
        if (!store.isInstalled(model)) throw TranscriptionEngineError.ModelUnavailable()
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
        return Loaded(model, recognizer, vad)
    }

    /**
     * An installed model sherpa-onnx refused to build. Not [TranscriptionEngineError.ModelUnavailable],
     * whose sentence blames the connection; the bubble or the test panel shows [loadFailure] as it is.
     */
    private fun couldNotLoad() = TranscriptionEngineError.Failed(loadFailure)

    /** Runs on [dispatcher]. */
    private fun freeLoaded() {
        val old = loaded ?: return
        loaded = null
        old.vad.release()
        old.recognizer.release()
    }

    /** A loaded model: the recogniser and the VAD that segments its input. */
    private class Loaded(val model: TranscriptionModelId, val recognizer: OfflineRecognizer, val vad: Vad)

    companion object {
        /** The app's instance; its ready marker is `transcription.sherpa-qwen3.ready`. */
        const val ENGINE_ID = "sherpa-qwen3"

        /** The debug Developer screen's instance, apart from the app's so a test run cannot mark the app's model ready. */
        const val TEST_ENGINE_ID = "sherpa-qwen3-test"

        /** The app's engine: id [ENGINE_ID], downloads a missing model in [prepare]. */
        fun forApp(store: QwenModelFiles) = SherpaQwenEngine(
            store, qwenDispatcher(), ENGINE_ID, downloadsMissingModel = true, loadFailure = TranscriptionEngineError.FAILED,
        )

        /** The debug test path's engine: id [TEST_ENGINE_ID], never downloads (a missing model is "not downloaded"). */
        fun forTestPath(store: QwenModelFiles) = SherpaQwenEngine(
            store, qwenDispatcher(), TEST_ENGINE_ID, downloadsMissingModel = false, loadFailure = TestTranscription.COULD_NOT_LOAD,
        )

        /**
         * Makes sure [model]'s files and the VAD are on disk before anything native is built: nothing
         * to do when they are; otherwise [QwenModelFiles.install] when [downloads], forwarding its
         * 0…1 to [progress]. Like `WhisperCppEngine.prepare`, any download failure becomes
         * [TranscriptionEngineError.ModelUnavailable] (its sentence asks to check the connection)
         * and a cancellation passes through. Without [downloads], a missing model is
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
