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
 * Qwen3-ASR through sherpa-onnx behind [TranscriptionEngine]: the **debug-only** test engine the
 * owner compares with Whisper (design doc `2026-11-30-qwen3-asr-test-engine-design.md`, "Engine").
 * It lives in the debug source set; release builds have neither this class nor the library
 * ([QwenEngineProvider] answers null there).
 *
 * Qwen3-ASR takes a bounded input (`maxTotalLen` 512 tokens for prompt, audio and text), so a note
 * is cut by sherpa-onnx's Silero VAD into speech segments of at most [MAX_SEGMENT_SECONDS], each is
 * decoded on its own stream and the texts are joined ([QwenTranscriptJoin]). A pinned language
 * Qwen3-ASR knows goes in as the per-stream `language` option ([QwenLanguage]); otherwise the model
 * detects per segment. sherpa-onnx does not report the detected language.
 *
 * [prepare] never downloads: the files come from [QwenModelStore.install]. Every sherpa object
 * holds native memory and is freed explicitly; all sherpa calls run on one thread (`shroud-qwen`),
 * one decode at a time. Audio and text stay in memory and are never logged.
 */
class SherpaQwenEngine internal constructor(
    private val store: QwenModelStore,
    private val dispatcher: CoroutineDispatcher,
) : TranscriptionEngine {

    /** The engine on its own `shroud-qwen` thread. */
    constructor(store: QwenModelStore) : this(store, qwenDispatcher())

    override val id: String = ENGINE_ID

    /** The recogniser and VAD in memory; touched only on [dispatcher]'s one thread. */
    private var loaded: Loaded? = null

    /** The model the last [prepare] asked for; [transcribe] loads it again after [release]. Same thread. */
    private var prepared: TranscriptionModelId? = null

    /**
     * Loads [model], first freeing a different one that is loaded. Answers
     * [TranscriptionEngineError.ModelUnavailable] for a Whisper model or when any of [model]'s
     * files or the VAD is missing — checked before any native object is built, because a native
     * constructor can abort the process on a missing file —,
     * [TranscriptionEngineError.Failed] with [TestTranscription.COULD_NOT_LOAD] when the files are
     * there but sherpa-onnx cannot build the model from them, and
     * [TranscriptionEngineError.Unavailable] when the native library cannot load. [progress] gets
     * 1.0 once the model is loaded.
     */
    override suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)?) {
        if (model.family != TranscriptionModelFamily.Qwen3) throw TranscriptionEngineError.ModelUnavailable()
        if (!store.isInstalled(model)) throw TranscriptionEngineError.ModelUnavailable()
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
     * Segments [pcm16k] with the VAD and decodes each segment. No speech at all gives an empty
     * text, not an error. Loads the last prepared model again when [release] freed it;
     * [TranscriptionEngineError.ModelUnavailable] when nothing was ever prepared. A cancelled
     * caller stops after the segment being decoded; the native stream and VAD state are freed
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

    /** Runs on [dispatcher]. Feeds the VAD a second at a time and decodes each finished segment at once. */
    private suspend fun segmentAndDecode(live: Loaded, pcm16k: FloatArray, language: String?): List<String> {
        val parts = ArrayList<String>()
        val vad = live.vad
        vad.reset()
        try {
            var offset = 0
            while (offset < pcm16k.size) {
                currentCoroutineContext().ensureActive()
                val end = minOf(offset + FEED_SAMPLES, pcm16k.size)
                vad.acceptWaveform(pcm16k.copyOfRange(offset, end))
                offset = end
                drain(live, language, parts)
            }
            vad.flush()
            drain(live, language, parts)
        } finally {
            // Drops buffered audio and queued segments, so nothing of this note outlives the call.
            vad.reset()
        }
        return parts
    }

    /** Decodes and pops every segment the VAD has finished, checking for cancellation before each. */
    private suspend fun drain(live: Loaded, language: String?, parts: MutableList<String>) {
        while (!live.vad.empty()) {
            currentCoroutineContext().ensureActive()
            val samples = live.vad.front().samples
            live.vad.pop()
            // The VAD cuts long speech near maxSpeechDuration but does not promise it; equal pieces
            // keep every decode inside Qwen3-ASR's token budget and leave no tiny tail.
            for ((index, piece) in QwenSegments.split(samples.size, MAX_SEGMENT_SAMPLES).withIndex()) {
                if (index > 0) currentCoroutineContext().ensureActive()
                val part = if (piece.first == 0 && piece.last == samples.size - 1) samples else samples.copyOfRange(piece.first, piece.last + 1)
                parts += decode(live.recognizer, part, language)
            }
        }
    }

    /** One segment on its own stream; the stream is freed before this returns. */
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
     * whose sentence blames the connection; the panel shows this fixed sentence as it is.
     */
    private fun couldNotLoad() = TranscriptionEngineError.Failed(TestTranscription.COULD_NOT_LOAD)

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
        const val ENGINE_ID = "sherpa-qwen3"

        /** Longest speech segment decoded at once. Measured: complete text up to 26 s; 20 s leaves room. */
        const val MAX_SEGMENT_SECONDS = 20f

        /** Silence that ends a speech segment. A first guess, to be tuned on a device: the library's 0.25 s splits speech too often. */
        const val MIN_SILENCE_SECONDS = 0.5f

        /** sherpa-onnx `numThreads` for the recogniser. */
        const val THREADS = 4

        /** Qwen3-ASR's text budget per segment; the library's 128 cuts fast speech inside 20 s. */
        const val MAX_NEW_TOKENS = 256

        /** sherpa-onnx gives no confidence for Qwen3-ASR. [TranscriptionOutput.confidence] is not nullable, so 0. */
        const val NO_CONFIDENCE = 0.0

        private const val SAMPLE_RATE = 16_000
        private const val FEED_SAMPLES = SAMPLE_RATE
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

        /** Silero with the segment cap; the library's default `maxSpeechDuration` is 5 s. */
        private fun vadConfig(model: File) = VadModelConfig(
            sileroVadModelConfig = SileroVadModelConfig(
                model = model.path,
                maxSpeechDuration = MAX_SEGMENT_SECONDS,
                minSilenceDuration = MIN_SILENCE_SECONDS,
            ),
            sampleRate = SAMPLE_RATE,
            numThreads = 1,
        )
    }
}
