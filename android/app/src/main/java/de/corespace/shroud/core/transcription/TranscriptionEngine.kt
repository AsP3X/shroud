package de.corespace.shroud.core.transcription

/**
 * The only decode contract chat and recording talk to (iOS `TranscriptionEngine.swift:9-21`;
 * media-voice-links §9.1). Android takes 16 kHz mono float PCM; decoding the container happens
 * before this (`AudioPcmDecoder`). A new backend is a new type; [TranscriptionSession] owns it.
 *
 * Throws [TranscriptionEngineError]. Nothing here sends audio or text off the device.
 */
interface TranscriptionEngine {
    /** Stable id, also the prefs suffix of `transcription.<id>.ready` so a test double or test engine cannot mark the app's model installed. */
    val id: String

    /** Downloads (if this backend does) and loads [model]. [progress] is 0…1. */
    suspend fun prepare(model: TranscriptionModelId, progress: ((Double) -> Unit)? = null)

    /**
     * Makes sure [model]'s files are on disk (downloading them if this backend does) without loading
     * it. Default: [prepare], for a backend with no separate download step; that one loads too.
     */
    suspend fun download(model: TranscriptionModelId, progress: ((Double) -> Unit)? = null) = prepare(model, progress)

    /**
     * The user asked for the coming run: a backend that refuses to load after a load ended the
     * process may try once more. Default: nothing to forget.
     */
    suspend fun retryFailedLoad() {}

    /** Transcribes [pcm16k]. Detects the language when [TranscriptionRequest.language] is null. */
    suspend fun transcribe(pcm16k: FloatArray, request: TranscriptionRequest): TranscriptionOutput

    /** Frees whatever the loaded model holds. The next [transcribe] may need [prepare] again. Default: nothing to free. */
    suspend fun release() {}
}
