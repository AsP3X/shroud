package de.corespace.shroud.core.transcription

import android.annotation.SuppressLint
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import java.io.File
import java.io.IOException

/** A Whisper weights file the store can fetch and verify: name, exact size and SHA-256 (lower-case hex). */
interface WhisperModelSpec {
    val fileName: String
    val sizeBytes: Long
    val sha256: String
}

/**
 * The Whisper weights Android offers (media-voice-links §9.9; P7): ggml q5_1 files from the
 * whisper.cpp model repository, each pinned by size and SHA-256 (checked 2026-10-01 against
 * Hugging Face's `X-Linked-Size` / `X-Linked-ETag` and a full download).
 *
 * @property id the `TranscriptionModelId` raw value (`base`, `small`; iOS `TranscriptionModelID`,
 *   `TranscriptionTypes.swift:5-23`) under prefs `transcription.model` (W3-TRANSCRIPTION).
 */
enum class WhisperModelFile(
    val id: String,
    override val fileName: String,
    override val sizeBytes: Long,
    override val sha256: String,
) : WhisperModelSpec {
    /** The default (P7): fast on mid-range phones, the web's default size class. */
    BaseQ5_1("base", "ggml-base-q5_1.bin", 59_707_625L, "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898"),

    /** Opt-in (P7), the size class of the iOS default; only where the benchmark gate allows it. */
    SmallQ5_1("small", "ggml-small-q5_1.bin", 190_085_487L, "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb"),
    ;

    companion object {
        val DEFAULT = BaseQ5_1

        fun forId(id: String?): WhisperModelFile? = entries.firstOrNull { it.id == id }

        /**
         * The file the debug Whisper test path checks and loads for [model]: its own file for
         * `base` and `small`, [DEFAULT] for anything else (a Qwen id never names a Whisper file).
         * `TranscriptionModule` hands it to the test coordinator as `whisperInstalled`.
         */
        fun forTestModel(model: TranscriptionModelId): WhisperModelFile = forId(model.raw) ?: DEFAULT
    }
}

/** Why a model download failed, so a screen can word it without reading [WhisperModelException.message]. */
enum class ModelFailureKind {
    /** The phone has too little free space for the file. */
    NoSpace,

    /** The server answered with an error status or an unusable range. */
    Http,

    /** The file arrived with the wrong size or checksum. */
    Integrity,

    /** The connection failed or broke off. */
    Network,

    /** Anything else (a file that cannot be created or moved). */
    Other,
}

/**
 * A model could not be fetched or verified. The message names the step, never a token or path; it is
 * for logs and tests. [kind] is what a screen words its own sentence from.
 */
class WhisperModelException(
    message: String,
    cause: Throwable? = null,
    val kind: ModelFailureKind = ModelFailureKind.Other,
) : IOException(message, cause)

/**
 * Whisper weights on disk: `noBackupFilesDir/whisper/<file>` (00-plan §1.5). Public weights, so not
 * sealed and **kept** across Log Out and removal (iOS keeps them too, `DeviceDataWipe.swift:225-232`;
 * the wipe's keep list, W2-AUTH-WIPE, must name the directory). The Android port of WhisperKit's download and
 * model folder (`WhisperKitEngine.swift:17-40, :145-173`).
 *
 * Downloads come from the pinned revision of `huggingface.co/ggerganov/whisper.cpp` over HTTPS with
 * a client of their own: no Shroud token, no cookies, redirects only within HTTPS (Hugging Face sends
 * the file from its CDN). Hugging Face sees the phone's address, as for iOS and the web. A download
 * resumes from `<file>.part` with `Range` after an interruption, is checked against the pinned size
 * and SHA-256 and only then renamed into place, so an installed file is always a verified one.
 *
 * Concurrent [ensure] calls for the same model share one download (the second waits and finds it
 * installed); W3-TRANSCRIPTION's `TranscriptionSession` adds its own single flight on top.
 *
 * @param baseUrl the directory URL the files are fetched from; tests point it at a MockWebServer.
 * @param usableSpace free bytes for the model directory; `TranscriptionModule` passes
 *   `StorageManager.getAllocatableBytes` (clearable caches count), tests fake a full disk, and the
 *   plain `File.usableSpace` default is the conservative fallback.
 * @param catalog every file this store manages; anything else in [directory] is pruned before a download.
 */
@SuppressLint("UsableSpace") // the default only; the app passes StorageManager.getAllocatableBytes
class WhisperModelStore(
    val directory: File,
    http: OkHttpClient,
    private val baseUrl: HttpUrl = PINNED_BASE_URL.toHttpUrl(),
    private val io: CoroutineDispatcher = Dispatchers.IO,
    usableSpace: (File) -> Long = { it.usableSpace },
    private val catalog: List<WhisperModelSpec> = WhisperModelFile.entries,
) {
    private val downloader = PinnedFileDownloader(http, usableSpace, io)

    private val locks: Map<String, Mutex> = catalog.associate { it.fileName to Mutex() }

    private fun lockOf(model: WhisperModelSpec): Mutex =
        requireNotNull(locks[model.fileName]) { "${model.fileName} is not in this store's catalog" }

    /** Where [model] lives once installed. */
    fun file(model: WhisperModelSpec): File = File(directory, model.fileName)

    /** True when [model] is downloaded and verified (a file of the pinned size; only verified files get this name). */
    fun isInstalled(model: WhisperModelSpec): Boolean = file(model).length() == model.sizeBytes

    /** Bytes on disk for [model]: the pinned size when installed, else what a resumed download keeps. */
    fun downloadedBytes(model: WhisperModelSpec): Long =
        if (isInstalled(model)) model.sizeBytes else partFile(model).length().coerceAtMost(model.sizeBytes)

    /**
     * Returns the installed file of [model], downloading it first when needed.
     *
     * Disk and network work runs on the IO dispatcher; callers may be on the main thread.
     *
     * @param progress fraction 0…1 of the file on disk (a resumed download starts above 0), at most
     *   once per 0.1 % from the download's thread, plus a final 1.0 from the caller's.
     * @throws WhisperModelException on a network or HTTP failure, too little space, or a file that
     *   fails the size or SHA-256 check (the partial file is deleted then; after a network failure it
     *   is kept for the next attempt).
     */
    suspend fun ensure(model: WhisperModelSpec, progress: ((Double) -> Unit)? = null): File =
        lockOf(model).withLock {
            withContext(io) { if (!isInstalled(model)) download(model, progress) }
            progress?.invoke(1.0)
            file(model)
        }

    /** Deletes [model] and any partial download of it. */
    suspend fun delete(model: WhisperModelSpec) = lockOf(model).withLock {
        withContext(io) {
            file(model).delete()
            partFile(model).delete()
        }
    }

    /** Deletes files in [directory] that are no model of the catalog (older revisions, strays). Never throws. */
    fun pruneUnknownFiles() {
        val known = catalog.flatMap { listOf(it.fileName, it.fileName + PART_SUFFIX) }.toSet()
        directory.listFiles()?.forEach { if (it.isFile && it.name !in known) it.delete() }
    }

    private fun partFile(model: WhisperModelSpec) = File(directory, model.fileName + PART_SUFFIX)

    private suspend fun download(model: WhisperModelSpec, progress: ((Double) -> Unit)?) {
        if (!directory.isDirectory && !directory.mkdirs() && !directory.isDirectory) {
            throw WhisperModelException("could not create the model directory")
        }
        pruneUnknownFiles()
        val url = baseUrl.newBuilder().addPathSegment(model.fileName).build().toString()
        val pinned = PinnedFile(model.fileName, model.sizeBytes, model.sha256)
        downloader.fetch(url, file(model), pinned) { bytes -> progress?.invoke(bytes.toDouble() / model.sizeBytes) }
    }

    companion object {
        /** `noBackupFilesDir/<DIRECTORY>` (00-plan §1.5). */
        const val DIRECTORY = "whisper"

        /** Pinned revision of the whisper.cpp model repository on Hugging Face (media §9.9). */
        const val PINNED_REVISION = "5359861c739e955e79d9a303bcbc70fb988958b1"
        const val PINNED_BASE_URL = "https://huggingface.co/ggerganov/whisper.cpp/resolve/$PINNED_REVISION/"

        const val PART_SUFFIX = PinnedFileDownloader.PART_SUFFIX

        /** Start of `Content-Range: bytes <start>-<end>/<total>`, or null (see [PinnedFileDownloader]). */
        internal fun rangeStart(header: String): Long? = PinnedFileDownloader.rangeStart(header)
    }
}
