package de.corespace.shroud.core.transcription

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File

/**
 * One downloadable Qwen3-ASR model: a Hugging Face repository at a pinned commit and the files to
 * fetch from it, each pinned by size and SHA-256.
 *
 * @property id the model this spec installs; [QwenModelCatalog.vad] uses the first Qwen id as a placeholder.
 * @property files paths relative to the model's directory and to the repository root; may have a sub-folder.
 */
data class QwenModelSpec(
    val id: TranscriptionModelId,
    val repo: String,
    val revision: String,
    val files: List<PinnedFile>,
) {
    /** Sum of the pinned sizes of [files]. */
    val totalBytes: Long get() = files.sumOf { it.sizeBytes }
}

/**
 * The Qwen3-ASR models and the Silero VAD: the app's 0.6B and the debug-only 1.7B test model. Public weights; values recorded
 * 2026-11-30 (design doc, "Spike findings" → "Catalogue"): the revision is the `main` commit then, and
 * every file is pinned by exact size and SHA-256.
 */
object QwenModelCatalog {
    /** Silero VAD (v4, `silero_vad.onnx`), shared by both models; installed beside them under `vad/`. */
    val vad = QwenModelSpec(
        id = TranscriptionModelId.Qwen3_0_6B,
        repo = "csukuangfj/vad",
        revision = "fba88cd2e921609e7675c3aaf51e0b9b295da4bc",
        files = listOf(
            PinnedFile("silero_vad.onnx", 1_807_522L, "a35ebf52fd3ce5f1469b2a36158dba761bc47b973ea3382b3186ca15b1f5af28"),
        ),
    )

    private val tokenizerFiles = listOf(
        PinnedFile("tokenizer/merges.txt", 1_671_853L, "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
        PinnedFile("tokenizer/tokenizer_config.json", 12_487L, "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c"),
        PinnedFile("tokenizer/vocab.json", 2_776_833L, "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
    )

    /** The official sherpa-onnx package of Qwen3-ASR 0.6B (int8). */
    private val qwen06 = QwenModelSpec(
        id = TranscriptionModelId.Qwen3_0_6B,
        repo = "csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25",
        revision = "68818b2313fe77bd06f6a7c5068ff3ef59d02b8a",
        files = listOf(
            PinnedFile("conv_frontend.onnx", 44_148_281L, "d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e"),
            PinnedFile("encoder.int8.onnx", 182_491_662L, "60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9"),
            PinnedFile("decoder.int8.onnx", 755_914_231L, "4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771"),
        ) + tokenizerFiles,
    )

    /** An individual's export of Qwen3-ASR 1.7B (int8), same layout; hash-pinned, but nobody upstream vouches for it. */
    private val qwen17 = QwenModelSpec(
        id = TranscriptionModelId.Qwen3_1_7B,
        repo = "thieunv-asilla/sherpa-onnx-qwen3-asr-1.7B-int8",
        revision = "69eb686fd94a4a865bb5340a3d6ac0d7f1fec0d5",
        files = listOf(
            PinnedFile("conv_frontend.onnx", 48_080_441L, "3cb27a9fe94d95c938e476f2012b21aba2ec0bfceef33b0e58acd208946bafdd"),
            PinnedFile("encoder.int8.onnx", 314_222_162L, "a5deedae034ece715de8ed204378d8c77f889af3a60c2566581135e84cced7cd"),
            PinnedFile("decoder.int8.onnx", 2_037_458_645L, "c43c853fa6e97d08365cb8a5502b360b595cd43c00dc60e4d8ca7cc18cad460b"),
        ) + tokenizerFiles,
    )

    val models: List<QwenModelSpec> = listOf(qwen06, qwen17)

    /** The spec of [id], or null for an id this catalogue does not offer (a Whisper model). */
    fun spec(id: TranscriptionModelId): QwenModelSpec? = models.firstOrNull { it.id == id }
}

/**
 * What [SherpaQwenEngine] needs of the Qwen3-ASR files: where they are, whether they are complete,
 * and a way to fetch them. [QwenModelStore] is the app's; unit tests pass a fake.
 */
interface QwenModelFiles {
    /** True when every file of [id] and the VAD are in place. */
    fun isInstalled(id: TranscriptionModelId): Boolean

    /** The folder of [id]'s files. */
    fun directory(id: TranscriptionModelId): File

    /** The Silero VAD file, shared by every model. */
    fun vadFile(): File

    /**
     * Downloads what is missing of [id] and the VAD, verifying every file; [progress] is 0…1.
     * Throws on any failure; a cancelled caller cancels it.
     */
    suspend fun install(id: TranscriptionModelId, progress: (Double) -> Unit)
}

/**
 * Qwen3-ASR weights on disk: `noBackupFilesDir/qwen3-asr/<model id>/<path>` and
 * `noBackupFilesDir/qwen3-asr/vad/silero_vad.onnx`, apart from `whisper/` because
 * [WhisperModelStore.pruneUnknownFiles] deletes anything it does not know. Public weights, so
 * **kept** across Log Out in every build, like the Whisper weights (the wipe keep list names
 * [DIRECTORY]).
 *
 * Every file goes through [PinnedFileDownloader]: resumed from its `.part`, size and SHA-256
 * checked, then renamed into place. [install] is safe to repeat after a failure or a cancellation;
 * files already in place are skipped.
 *
 * @param baseUrl the Hugging Face origin; tests point it at a MockWebServer. Files come from
 *   `<baseUrl>/<repo>/resolve/<revision>/<path>`.
 * @param catalog the models this store manages; tests pass small fakes.
 * @param vad the VAD this store manages.
 */
class QwenModelStore(
    val directory: File,
    private val downloader: PinnedFileDownloader,
    private val baseUrl: String = "https://huggingface.co",
    private val catalog: List<QwenModelSpec> = QwenModelCatalog.models,
    private val vad: QwenModelSpec = QwenModelCatalog.vad,
) : QwenModelFiles {
    private val lock = Mutex()

    /** Where [id]'s files live (the model's own folder; the tokenizer is in its `tokenizer/` sub-folder). */
    override fun directory(id: TranscriptionModelId): File = File(directory, id.raw)

    /** The Silero VAD file, shared by every model. */
    override fun vadFile(): File = resolve(File(directory, VAD_DIR), vad.files.first().path)

    /**
     * True when every file of [id] and the VAD exist at their pinned size. Only verified files get
     * their final name, so this cheap check stands in for hashing (as [WhisperModelStore.isInstalled]).
     */
    override fun isInstalled(id: TranscriptionModelId): Boolean {
        val spec = specOf(id) ?: return false
        return present(File(directory, VAD_DIR), vad) && present(directory(id), spec)
    }

    /**
     * Downloads what is missing of [id] and the VAD (the VAD first), verifying every file.
     *
     * @param progress fraction 0…1 of the bytes of the VAD and the model on disk, ending at 1.0.
     * @throws WhisperModelException on a network or HTTP failure, too little space, or a file that
     *   fails the size or SHA-256 check.
     * @throws IllegalArgumentException when [id] is not in the catalogue or a path escapes the directory.
     */
    override suspend fun install(id: TranscriptionModelId, progress: (Double) -> Unit): Unit = lock.withLock {
        val spec = requireNotNull(specOf(id)) { "${id.raw} is not in this store's catalog" }
        val total = (vad.totalBytes + spec.totalBytes).toDouble()
        var done = 0L
        for ((model, folder) in listOf(vad to File(directory, VAD_DIR), spec to directory(id))) {
            for (file in model.files) {
                val target = resolve(folder, file.path)
                if (target.length() != file.sizeBytes) {
                    val before = done
                    downloader.fetch(url(model, file), target, file) { bytes -> progress((before + bytes) / total) }
                }
                done += file.sizeBytes
                progress(done / total)
            }
        }
    }

    /**
     * Deletes [id]'s folder with any partial download in it; the VAD and every other model stay.
     * Takes the install lock, as [deleteAll] does. Settings › Developer removes the 1.7B test model
     * with it; the app's 0.6B is never deleted this way.
     */
    suspend fun delete(id: TranscriptionModelId) {
        lock.withLock { withContext(Dispatchers.IO) { directory(id).deleteRecursively() } }
    }

    /**
     * Deletes every model, the VAD and any partial download. Takes the install lock, so it waits for
     * a running [install] to end instead of pulling the folder out from under it; cancel the install
     * first to make it end sooner. Nothing in the app calls it now; the device wipe keeps the folder.
     */
    suspend fun deleteAll() {
        lock.withLock { withContext(Dispatchers.IO) { directory.deleteRecursively() } }
    }

    private fun specOf(id: TranscriptionModelId) = catalog.firstOrNull { it.id == id }

    private fun present(folder: File, spec: QwenModelSpec) =
        spec.files.all { resolve(folder, it.path).length() == it.sizeBytes }

    private fun url(spec: QwenModelSpec, file: PinnedFile) =
        "${baseUrl.trimEnd('/')}/${spec.repo}/resolve/${spec.revision}/${file.path}"

    companion object {
        /** `noBackupFilesDir/<DIRECTORY>`. */
        const val DIRECTORY = "qwen3-asr"

        private const val VAD_DIR = "vad"

        /**
         * [path] under [folder], refusing an absolute path or one with a `..` segment, so a catalogue
         * entry can never write outside the model's folder.
         */
        internal fun resolve(folder: File, path: String): File {
            require(path.isNotEmpty() && !path.startsWith("/") && !path.startsWith("\\") && !File(path).isAbsolute) {
                "catalogue path must be relative: $path"
            }
            require(path.split('/', '\\').none { it == ".." }) { "catalogue path must not contain ..: $path" }
            return File(folder, path)
        }
    }
}
