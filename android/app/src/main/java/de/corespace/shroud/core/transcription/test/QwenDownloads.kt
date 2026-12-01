package de.corespace.shroud.core.transcription.test

import de.corespace.shroud.core.transcription.ModelFailureKind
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
 * @property busyHintFor the model the user tapped while [downloading] was running; its row says so
 *   until that download ends.
 */
data class QwenDownloadState(
    val downloading: TranscriptionModelId? = null,
    val fraction: Double = 0.0,
    val failedModel: TranscriptionModelId? = null,
    val failure: String? = null,
    val busyHintFor: TranscriptionModelId? = null,
)

/**
 * Debug-only: runs the Developer screen's model download in the process, so it keeps going when the
 * screen is left and cannot be started twice. Owned by `TranscriptionModule`; the screen only reads
 * [state] and calls [start], [cancel] and [deleteTestModelsInBackground].
 *
 * It is handed the store's `install` and a delete of the test-only files as functions, so it knows
 * nothing of files. A
 * finished download selects its model (through `onInstalled`) only when the files are still there
 * and the user's choice [selection] is the one it was when the download started. A failed or
 * cancelled download leaves its sentence in [state] until the next [start], which resumes from the
 * `.part`.
 *
 * @param deleteTestModels removes the downloaded test-only models (the Qwen3-ASR 1.7B), never the
 *   app's own model or the VAD.
 * @param selection the test model chosen right now, or null for Off.
 * @param isInstalled whether the model's files are on disk right now.
 */
class QwenDownloads(
    private val install: suspend (TranscriptionModelId, (Double) -> Unit) -> Unit,
    private val deleteTestModels: suspend () -> Unit,
    private val scope: CoroutineScope,
    private val selection: () -> TranscriptionModelId?,
    private val isInstalled: (TranscriptionModelId) -> Boolean,
) {
    private val _state = MutableStateFlow(QwenDownloadState())

    /** The download as it stands now. */
    val state: StateFlow<QwenDownloadState> = _state.asStateFlow()

    /** Guards [job] and every write to [_state]; nothing suspends while it is held. */
    private val lock = Any()
    private var job: Job? = null

    /**
     * Starts fetching [model] and, once it is complete and verified, calls [onInstalled], unless the
     * choice changed meanwhile. While a download is running this starts nothing and marks [model] in
     * [QwenDownloadState.busyHintFor].
     */
    fun start(model: TranscriptionModelId, onInstalled: (TranscriptionModelId) -> Unit) {
        synchronized(lock) {
            if (job?.isActive == true) {
                _state.value = _state.value.copy(busyHintFor = model)
                return
            }
            val chosenAtStart = selection()
            _state.value = QwenDownloadState(downloading = model)
            val started = scope.launch(start = CoroutineStart.LAZY) { run(model, chosenAtStart, onInstalled) }
            job = started
            started.invokeOnCompletion { cause -> ended(started, model, cause) }
            started.start()
        }
    }

    /** Stops the running download; its partial file stays for the next try. */
    fun cancel() {
        synchronized(lock) { job }?.cancel()
    }

    /**
     * Stops any download, waits for it to end, calls [onStopped] (the caller turns the test model off
     * there, after any late selection), then deletes the test-only models ([deleteTestModels]), so the
     * delete never meets a running install. Leaves [state] clean. Runs on the holder's own scope, so
     * leaving the screen does not cut it short; returns at once. [onDone] runs after the files are gone.
     */
    fun deleteTestModelsInBackground(onStopped: () -> Unit = {}, onDone: () -> Unit = {}) {
        scope.launch {
            synchronized(lock) { job }?.let { it.cancel(); it.join() }
            onStopped()
            deleteTestModels()
            synchronized(lock) { _state.value = QwenDownloadState() }
            onDone()
        }
    }

    private suspend fun run(model: TranscriptionModelId, chosenAtStart: TranscriptionModelId?, onInstalled: (TranscriptionModelId) -> Unit) {
        val me = coroutineContext.job
        try {
            install(model) { fraction -> progress(me, fraction.coerceIn(0.0, 1.0)) }
            // Selected while this is still the current run, so a later start cannot be undone by it;
            // and only if the user has not picked something else since, and the files are still there.
            if (selection() == chosenAtStart && isInstalled(model)) onInstalled(model)
            write(me, QwenDownloadState())
        } catch (cancelled: CancellationException) {
            write(me, QwenDownloadState(failedModel = model, failure = CANCELLED))
            throw cancelled
        } catch (e: Exception) {
            write(me, QwenDownloadState(failedModel = model, failure = downloadFailureSentence(e)))
        }
    }

    /**
     * The run [started] for [model] ended. A job cancelled before its first dispatch never runs its
     * body, so [run]'s `catch` never wrote "cancelled"; while the state still shows this run as
     * downloading, write it here, so every way a run ends leaves a terminal, tappable row.
     */
    private fun ended(started: Job, model: TranscriptionModelId, cause: Throwable?) {
        synchronized(lock) {
            if (job !== started) return
            if (cause is CancellationException && _state.value.downloading == model) {
                _state.value = QwenDownloadState(failedModel = model, failure = CANCELLED)
            }
            job = null
        }
    }

    private fun write(run: Job, state: QwenDownloadState) {
        synchronized(lock) { if (job === run) _state.value = state }
    }

    /** A progress tick: keeps a busy hint a second tap left on another row. */
    private fun progress(run: Job, fraction: Double) {
        synchronized(lock) { if (job === run) _state.value = _state.value.copy(fraction = fraction) }
    }

    companion object {
        const val CANCELLED = "Download cancelled."
    }
}

/**
 * The one-line sentence Settings › Developer shows for a failed download. Chosen from the failure's
 * [ModelFailureKind], never from its message, so no URL, path, status body or class name can reach
 * the screen. A cancellation is not a failure and has its own [QwenDownloads.CANCELLED].
 */
fun downloadFailureSentence(error: Throwable): String =
    when ((error as? WhisperModelException)?.kind) {
        ModelFailureKind.NoSpace -> "Not enough free space for this model."
        ModelFailureKind.Integrity -> "The downloaded file was damaged. Try again."
        ModelFailureKind.Network -> "The download was interrupted. Try again."
        ModelFailureKind.Http, ModelFailureKind.Other, null -> "The download failed. Try again."
    }
