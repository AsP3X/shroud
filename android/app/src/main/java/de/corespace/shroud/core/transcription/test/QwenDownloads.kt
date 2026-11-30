package de.corespace.shroud.core.transcription.test

import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.WhisperModelException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlin.coroutines.coroutineContext

/**
 * Where Settings › Developer's Qwen download stands. At most one model downloads at a time.
 *
 * @property downloading the model being fetched, or null.
 * @property fraction 0…1 of that download.
 * @property failedModel the model whose last download failed or was cancelled, until the next start.
 * @property failure a one-line sentence for [failedModel]; never a path, URL or stack trace.
 */
data class QwenDownloadState(
    val downloading: TranscriptionModelId? = null,
    val fraction: Double = 0.0,
    val failedModel: TranscriptionModelId? = null,
    val failure: String? = null,
)

/**
 * Debug-only: runs the Developer screen's model download in the process, so it keeps going when the
 * screen is left and cannot be started twice. Owned by `TranscriptionModule`; the screen only reads
 * [state] and calls [start], [cancel] and [deleteAllModels].
 *
 * It is handed the store's `install` and `deleteAll` as functions, so it knows nothing of files. A
 * model is selected (through `onInstalled`) only after its install succeeded. A failed or cancelled
 * download leaves its sentence in [state] until the next [start], which resumes from the `.part`.
 */
class QwenDownloads(
    private val install: suspend (TranscriptionModelId, (Double) -> Unit) -> Unit,
    private val deleteAll: suspend () -> Unit,
    private val scope: CoroutineScope,
) {
    private val _state = MutableStateFlow(QwenDownloadState())

    /** The download as it stands now. */
    val state: StateFlow<QwenDownloadState> = _state.asStateFlow()

    /** Guards [job] and every write to [_state]; nothing suspends while it is held. */
    private val lock = Any()
    private var job: Job? = null

    /**
     * Starts fetching [model] and, once it is complete and verified, calls [onInstalled]. Ignored
     * while a download is running.
     */
    fun start(model: TranscriptionModelId, onInstalled: (TranscriptionModelId) -> Unit) {
        synchronized(lock) {
            if (job?.isActive == true) return
            _state.value = QwenDownloadState(downloading = model)
            val started = scope.launch(start = CoroutineStart.LAZY) { run(model, onInstalled) }
            job = started
            started.invokeOnCompletion { synchronized(lock) { if (job === started) job = null } }
            started.start()
        }
    }

    /** Stops the running download; its partial file stays for the next try. */
    fun cancel() {
        synchronized(lock) { job }?.cancel()
    }

    /**
     * Stops any download, waits for it to end, then deletes every downloaded test model, so the
     * delete never meets a running install. Leaves [state] clean.
     */
    suspend fun deleteAllModels() {
        synchronized(lock) { job }?.let { it.cancel(); it.join() }
        deleteAll()
        synchronized(lock) { _state.value = QwenDownloadState() }
    }

    private suspend fun run(model: TranscriptionModelId, onInstalled: (TranscriptionModelId) -> Unit) {
        val me = coroutineContext.job
        try {
            install(model) { fraction -> write(me, QwenDownloadState(downloading = model, fraction = fraction.coerceIn(0.0, 1.0))) }
            // Selected while this is still the current run, so a later start cannot be undone by it.
            onInstalled(model)
            write(me, QwenDownloadState())
        } catch (cancelled: CancellationException) {
            write(me, QwenDownloadState(failedModel = model, failure = CANCELLED))
            throw cancelled
        } catch (e: Throwable) {
            // Only the store's own sentences are shown; anything else may hold a URL or a path.
            val sentence = (e as? WhisperModelException)?.message?.takeIf { it.isNotBlank() } ?: GENERIC_FAILURE
            write(me, QwenDownloadState(failedModel = model, failure = sentence))
        }
    }

    private fun write(run: Job, state: QwenDownloadState) {
        synchronized(lock) { if (job === run) _state.value = state }
    }

    companion object {
        const val CANCELLED = "Download cancelled."
        const val GENERIC_FAILURE = "The download did not finish. Try again."
    }
}
