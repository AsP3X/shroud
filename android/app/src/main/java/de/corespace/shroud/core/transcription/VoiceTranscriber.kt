package de.corespace.shroud.core.transcription

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import java.util.Locale
import java.util.UUID
import kotlin.coroutines.CoroutineContext

/**
 * 16 kHz mono PCM from a voice-note container. Throws when [bytes] cannot be decoded.
 * Production passes [de.corespace.shroud.core.voice.AudioPcmDecoder.decodeMono16k].
 */
fun interface Pcm16kSource {
    fun decodeMono16k(bytes: ByteArray, mime: String): FloatArray
}

/**
 * On-device transcription of voice notes (iOS `VoiceTranscriber`, `VoiceTranscriber.swift:81-316`;
 * media-voice-links §9.5). [VoiceTranscription] for the composer and the bubbles.
 *
 * The app's engine is Qwen3-ASR 0.6B (`SherpaQwenEngine`, through [session]). Language: a Settings
 * pin goes on the request and the engine is told it when Qwen3-ASR knows the language; otherwise
 * (Automatic, or a pin Qwen3-ASR lacks) the model detects it. The request still carries the
 * device's languages and this chat's history (read only), which a Whisper engine would weigh;
 * Qwen3-ASR does not use them. [transcribe]'s [hints][VoiceTranscription.transcribe] are chat
 * words carried on the request; neither engine prompts with them (§9.4).
 * A locked history key does not throw: the note is still decoded, and the memory writes nothing.
 * Audio, text and language stats stay on the device. The only network is the model download.
 *
 * Callers are on the main thread (the composer and the bubbles): the library probe, the audio
 * decode and the resample run on [compute] and the sealed stats write on [io], so a long note does
 * not freeze the app.
 *
 * @param nativeLoaded whether the engine's native library loads on this device (`SherpaNative.isLoadable`);
 *   asked on [compute] the first time a model is prepared or a note transcribed, never on the caller's thread.
 */
class VoiceTranscriber(
    private val session: TranscriptionSession,
    private val language: TranscriptionLanguage,
    private val memory: TranscriptionLanguageMemory,
    private val nativeLoaded: () -> Boolean,
    private val decode: Pcm16kSource,
    private val installs: TranscriptionModelInstall = TranscriptionModelInstall(),
    private val compute: CoroutineContext = Dispatchers.Default,
    private val io: CoroutineContext = Dispatchers.IO,
) : VoiceTranscription {
    private val available = MutableStateFlow(true)

    /**
     * True until the library probe has run and failed. The probe loads a native library, so it is
     * not run to fill this: it runs with the first [prepareModel] or [transcribe].
     */
    override val isAvailable: StateFlow<Boolean> = available.asStateFlow()
    override val install: StateFlow<TranscriptionInstallState> = installs.state

    /** [nativeLoaded] on [compute]; publishes the answer to [isAvailable]. */
    private suspend fun libraryLoads(): Boolean =
        withContext(compute) { nativeLoaded() }.also { available.value = it }

    /**
     * One download shared by every caller ([TranscriptionSession.download]); never loads the model,
     * so the record-start prefetch cannot run a load beside the recording. False when the library or
     * the download failed. Only the call that opened the install session paints it: a joiner waits
     * on the same download and must not set [install] back to transcribing after the owner has
     * already finished.
     */
    override suspend fun prepareModel(): Boolean {
        if (!libraryLoads()) return false
        val opened = installs.openSessionIfIdle()
        return try {
            session.download { fraction ->
                if (opened) installs.downloading(MODEL_NAME, fraction, fraction > 0.0)
            }
            if (opened) installs.transcribing()
            true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        } finally {
            if (opened) installs.finish()
        }
    }

    override suspend fun modelIsInstalled(): Boolean = session.isPrepared

    /**
     * Decodes [audio], biases the language with the pin or the sealed per-chat stats, and returns
     * the cleaned transcript ("" when there was no speech). Failures throw [TranscribeException]
     * whose message is a sentence for the user — never a path, and never the audio.
     *
     * The request takes its chat-lock ticket ([TranscriptionSession.admission]) as it starts, so a
     * lock while the audio is decoded or the note waits its turn refuses it even after the unlock.
     * With [userAsked] it first lets the engine retry a load that ended the app
     * ([TranscriptionSession.retryFailedLoad]); without it such an engine refuses with
     * [TranscriptionEngineError.COULD_NOT_LOAD].
     */
    override suspend fun transcribe(
        audio: ByteArray,
        mime: String,
        hints: List<String>,
        conversationId: UUID?,
        tracking: UUID?,
        userAsked: Boolean,
    ): String {
        val ticket = session.admission()
        if (!libraryLoads()) throw TranscribeException(TranscriptionEngineError.UNAVAILABLE)
        installs.begin(tracking)
        try {
            try {
                if (userAsked) session.retryFailedLoad()
                session.prepare(ticket = ticket) { fraction -> installs.downloading(MODEL_NAME, fraction, fraction > 0.0) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: TranscriptionEngineError) {
                throw TranscribeException(sentence(e))
            } catch (_: Exception) {
                throw TranscribeException(TranscriptionEngineError.MODEL_UNAVAILABLE)
            }
            installs.transcribing()
            val pcm = try {
                withContext(compute) { decode.decodeMono16k(audio, mime) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                throw TranscribeException(TranscriptionEngineError.FAILED)
            }
            val duration = pcm.size.toDouble() / SAMPLE_RATE
            val output = try {
                decodeVoiceNote(pcm, hints, conversationId, ticket)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: TranscriptionEngineError) {
                throw TranscribeException(sentence(e))
            } catch (_: Exception) {
                throw TranscribeException(TranscriptionEngineError.FAILED)
            }
            val text = VoiceTranscript.cleaned(output.text)
            val code = output.language
            val heard = output.languageProbability
            // Qwen3-ASR returns no language probability, so with it the chat's history no longer learns.
            if (code != null && heard != null && text.isNotEmpty()) {
                val weight = VoiceTranscript.learningWeight(duration, heard)
                if (weight > 0.0) withContext(io) { memory.record(code, conversationId, weight) }
            }
            return text
        } finally {
            installs.finish()
        }
    }

    override fun availableLocales(): List<Locale> = language.whisperLocales()

    override var languageOverride: Locale?
        get() = language.override
        set(value) {
            language.override = value
        }

    override var transcribesAutomatically: Boolean
        get() = language.transcribesAutomatically
        set(value) {
            language.transcribesAutomatically = value
        }

    override fun handOff(from: UUID, to: UUID) = installs.handOff(from, to)

    /**
     * One decode with the pin, else with the language left to the engine (`decodeVoiceNote`,
     * `VoiceTranscriber.swift`). The device's languages and this chat's history go on the request
     * for an engine that weighs its detection with them (Whisper); Qwen3-ASR detects on its own.
     * A note is never decoded again in a language the engine did not hear: forced, it translates.
     */
    private suspend fun decodeVoiceNote(pcm: FloatArray, contextual: List<String>, conversationId: UUID?, ticket: Long): TranscriptionOutput {
        val request = TranscriptionRequest.voiceNote(
            language = language.pinnedLanguage(),
            hints = contextual,
            candidateLanguages = TranscriptionLanguage.detectionCandidates(language.deviceLanguages()),
            languageHistory = memory.history(conversationId),
        )
        return session.transcribe(pcm, request, ticket)
    }

    private fun sentence(error: TranscriptionEngineError): String =
        error.message?.takeIf { it.isNotBlank() } ?: TranscriptionEngineError.FAILED

    private companion object {
        /** Named in the bubble's and Settings' download line: "Downloading speech model…". */
        const val MODEL_NAME = "speech model"
        const val SAMPLE_RATE = 16_000
    }
}
