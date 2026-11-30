package de.corespace.shroud.core.transcription

import android.annotation.SuppressLint
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

/** One file of a model: its path (relative to the model's directory and to the repository), exact size and SHA-256 (lower-case hex). */
data class PinnedFile(val path: String, val sizeBytes: Long, val sha256: String)

/**
 * The resumable, verified download shared by [WhisperModelStore] and [QwenModelStore]: one GET per
 * file (ranged when `<target>.part` exists), appended to the partial file next to the target, checked
 * against the pinned size and SHA-256 and only then renamed into place, so an installed file is
 * always a verified one. The partial file sits beside its target, never in a cache or temp directory.
 *
 * Uses a client of its own: no Shroud token, no cookies, redirects only within HTTPS (Hugging Face
 * sends the file from its CDN).
 *
 * @param usableSpace free bytes for a directory; the app passes `StorageManager.getAllocatableBytes`
 *   (clearable caches count), tests fake a full disk, and the plain `File.usableSpace` is the
 *   conservative fallback.
 */
@SuppressLint("UsableSpace") // the default only; the app passes StorageManager.getAllocatableBytes
class PinnedFileDownloader(
    http: OkHttpClient,
    private val usableSpace: (File) -> Long = { it.usableSpace },
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {
    private val client: OkHttpClient = http.newBuilder()
        .followRedirects(true)
        .followSslRedirects(false)
        .readTimeout(60, TimeUnit.SECONDS)
        .callTimeout(0, TimeUnit.SECONDS)
        .build()

    /**
     * Downloads [url] to [target], verified against [file]; returns when [target] is in place.
     * Disk and network work runs on the IO dispatcher.
     *
     * @param onBytes the bytes of [file] on disk (a resumed download starts above 0), at most once
     *   per 0.1 % of the file, from the download's thread.
     * @throws WhisperModelException on a network or HTTP failure, too little space, or a file that
     *   fails the size or SHA-256 check (the partial file is deleted then; after a network failure
     *   it is kept for the next attempt).
     */
    suspend fun fetch(url: String, target: File, file: PinnedFile, onBytes: (Long) -> Unit) = withContext(io) {
        val directory = target.parentFile ?: throw WhisperModelException("could not create the model directory")
        if (!directory.isDirectory && !directory.mkdirs() && !directory.isDirectory) {
            throw WhisperModelException("could not create the model directory")
        }
        val part = File(target.path + PART_SUFFIX)
        if (part.length() > file.sizeBytes) part.delete()
        if (part.length() < file.sizeBytes) {
            val needed = file.sizeBytes - part.length()
            if (usableSpace(directory) < needed + SPACE_MARGIN_BYTES) {
                throw WhisperModelException("not enough free space for the transcription model", kind = ModelFailureKind.NoSpace)
            }
            request(url, part, file, onBytes)
        }
        if (part.length() != file.sizeBytes) throw WhisperModelException("the model download ended early", kind = ModelFailureKind.Integrity)
        val digest = sha256Hex(part)
        if (digest != file.sha256) {
            part.delete()
            throw WhisperModelException("the downloaded model failed its checksum", kind = ModelFailureKind.Integrity)
        }
        if (!part.renameTo(target)) throw WhisperModelException("could not install the model")
    }

    /** One GET (ranged when a partial file exists) appended to [part]; cancelling the coroutine cancels the call. */
    private suspend fun request(url: String, part: File, file: PinnedFile, onBytes: (Long) -> Unit) = coroutineScope {
        val have = part.length()
        val request = Request.Builder()
            .url(url)
            .apply { if (have > 0) header("Range", "bytes=$have-") }
            .build()
        val call = client.newCall(request)
        val transfer = async(io) { transfer(call, file, part, have, onBytes) }
        try {
            transfer.await()
        } catch (cancelled: CancellationException) {
            call.cancel()
            throw cancelled
        }
    }

    private fun transfer(call: Call, file: PinnedFile, part: File, have: Long, onBytes: (Long) -> Unit) {
        val response = try {
            call.execute()
        } catch (e: IOException) {
            if (call.isCanceled()) throw CancellationException("the model download was cancelled")
            throw WhisperModelException("the model download failed", e, ModelFailureKind.Network)
        }
        response.use {
            val append = when (response.code) {
                206 -> {
                    // Only a range that starts where the partial file ends can be appended.
                    val start = response.header("Content-Range")?.let(::rangeStart)
                    if (start != have) {
                        part.delete()             // the next attempt starts over instead of failing again
                        throw WhisperModelException("the server answered a different range", kind = ModelFailureKind.Http)
                    }
                    true
                }
                200 -> false                      // the server ignored the range: start over
                416 -> {
                    // Nothing left to send: either the partial file is already complete, or it is
                    // junk; the size and checksum check that follows decides.
                    if (have != file.sizeBytes) part.delete()
                    return
                }
                else -> throw WhisperModelException("the model download failed (HTTP ${response.code})", kind = ModelFailureKind.Http)
            }
            val body = response.body
            var written = if (append) have else 0L
            var reported = -1L
            try {
                FileOutputStream(part, append).use { out ->
                    body.byteStream().use { input ->
                        val buffer = ByteArray(BUFFER_BYTES)
                        while (true) {
                            val read = input.read(buffer)
                            if (read < 0) break
                            if (written + read > file.sizeBytes) throw WhisperModelException("the model download is larger than expected", kind = ModelFailureKind.Integrity)
                            out.write(buffer, 0, read)
                            written += read
                            val permille = written * 1000 / file.sizeBytes
                            if (permille != reported) {
                                reported = permille
                                onBytes(written)
                            }
                        }
                    }
                }
            } catch (e: WhisperModelException) {
                part.delete()
                throw e
            } catch (e: IOException) {
                // Network failure or a cancelled call: keep what arrived for the next attempt. A
                // cancelled call stays a cancellation, so the caller's coroutine unwinds quietly.
                if (call.isCanceled()) throw CancellationException("the model download was cancelled")
                throw WhisperModelException("the model download was interrupted", e, ModelFailureKind.Network)
            }
        }
    }

    companion object {
        const val PART_SUFFIX = ".part"

        /** Headroom left on the disk after a download. */
        const val SPACE_MARGIN_BYTES = 50L * 1024 * 1024

        private const val BUFFER_BYTES = 64 * 1024

        /** Start of `Content-Range: bytes <start>-<end>/<total>`, or null. */
        internal fun rangeStart(header: String): Long? =
            Regex("""^\s*bytes\s+(\d+)-(\d+)/(\d+|\*)\s*$""").find(header)?.groupValues?.get(1)?.toLongOrNull()

        /** Lower-case hex SHA-256 of [file]. */
        internal fun sha256Hex(file: File): String {
            val digest = MessageDigest.getInstance("SHA-256")
            file.inputStream().use { input ->
                val buffer = ByteArray(BUFFER_BYTES)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    digest.update(buffer, 0, read)
                }
            }
            return digest.digest().joinToString("") { "%02x".format(it) }
        }
    }
}
