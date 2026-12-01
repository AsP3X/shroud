package de.corespace.shroud.ui.settings

import de.corespace.shroud.core.net.ApiClient
import de.corespace.shroud.core.transcription.PinnedFile
import de.corespace.shroud.core.transcription.PinnedFileDownloader
import de.corespace.shroud.core.transcription.QwenModelSpec
import de.corespace.shroud.core.transcription.QwenModelStore
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.WhisperModelFile
import de.corespace.shroud.core.transcription.WhisperModelStore
import de.corespace.shroud.core.transcription.test.QwenDownloadState
import de.corespace.shroud.core.transcription.test.TestTranscriptResult
import de.corespace.shroud.core.transcription.test.TestTranscriptState
import de.corespace.shroud.testing.TempDirRule
import de.corespace.shroud.ui.conversation.bubble.testPanelLines
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.io.RandomAccessFile

/** Settings › Developer's rows, sizes and tap rules, and the test panel's text per state. Pure. */
class DeveloperScreenStateTest {
    @get:Rule
    val temp = TempDirRule()

    private val http = ApiClient.defaultHttpClient()

    /** A Qwen store over the real catalogue: nothing installed. */
    private fun emptyQwen() = QwenModelStore(
        directory = File(temp.noBackupFilesDir, QwenModelStore.DIRECTORY),
        downloader = PinnedFileDownloader(http, usableSpace = { Long.MAX_VALUE }),
    )

    private fun whisper() = WhisperModelStore(File(temp.noBackupFilesDir, WhisperModelStore.DIRECTORY).apply { mkdirs() }, http)

    /** A Qwen store whose 0.6B is installed (tiny pinned files) and 1.7B is not. */
    private fun qwenWith06Installed(): QwenModelStore {
        val dir = File(temp.noBackupFilesDir, "q-installed")
        val vad = QwenModelSpec(TranscriptionModelId.Qwen3_0_6B, "r/v", "0".repeat(40), listOf(PinnedFile("silero_vad.onnx", 3, "0".repeat(64))))
        val small = QwenModelSpec(TranscriptionModelId.Qwen3_0_6B, "r/m", "0".repeat(40), listOf(PinnedFile("encoder.int8.onnx", 4, "0".repeat(64))))
        val large = QwenModelSpec(TranscriptionModelId.Qwen3_1_7B, "r/l", "0".repeat(40), listOf(PinnedFile("encoder.int8.onnx", 5, "0".repeat(64))))
        File(dir, "vad").mkdirs()
        File(dir, "vad/silero_vad.onnx").writeBytes(ByteArray(3))
        File(dir, "qwen3-0.6b").mkdirs()
        File(dir, "qwen3-0.6b/encoder.int8.onnx").writeBytes(ByteArray(4))
        return QwenModelStore(dir, PinnedFileDownloader(http, usableSpace = { Long.MAX_VALUE }), catalog = listOf(small, large), vad = vad)
    }

    @Test
    fun rowsListQwenThenWhisperWithSizesAndStatus() {
        val whisper = whisper()
        // Base is on disk at its pinned size; Small is not.
        RandomAccessFile(whisper.file(WhisperModelFile.BaseQ5_1), "rw").use { it.setLength(WhisperModelFile.BaseQ5_1.sizeBytes) }

        val rows = developerRows(qwenWith06Installed(), whisper, downloading = null)

        assertEquals(
            listOf(
                TranscriptionModelId.Qwen3_0_6B, TranscriptionModelId.Qwen3_1_7B, TranscriptionModelId.Base, TranscriptionModelId.Small,
            ),
            rows.map { it.model },
        )
        assertEquals(listOf("Qwen3-ASR 0.6B", "Qwen3-ASR 1.7B", "Whisper Base", "Whisper Small"), rows.map { it.title })
        assertEquals(listOf("0.99 GB", "2.4 GB", "60 MB", "190 MB"), rows.map { it.size })
        assertEquals(
            listOf(
                DeveloperModelRow.Status.Installed, DeveloperModelRow.Status.Download,
                DeveloperModelRow.Status.Installed, DeveloperModelRow.Status.Download,
            ),
            rows.map { it.status },
        )
        assertEquals(listOf(null, "Unofficial build. May not load on this phone.", null, null), rows.map { it.note })
    }

    @Test
    fun theDownloadingModelShowsDownloading() {
        val rows = developerRows(emptyQwen(), whisper(), downloading = TranscriptionModelId.Qwen3_1_7B)

        assertEquals(
            listOf(
                DeveloperModelRow.Status.Download, DeveloperModelRow.Status.Downloading,
                DeveloperModelRow.Status.Download, DeveloperModelRow.Status.Download,
            ),
            rows.map { it.status },
        )
    }

    @Test
    fun sizesAreTwoSignificantDigitsInDecimalUnits() {
        assertEquals("0.99 GB", DeveloperCopy.size(987_015_347L))
        assertEquals("2.4 GB", DeveloperCopy.size(2_404_222_421L))
        assertEquals("1.0 GB", DeveloperCopy.size(1_000_000_000L))
        assertEquals("60 MB", DeveloperCopy.size(59_707_625L))
        assertEquals("190 MB", DeveloperCopy.size(190_085_487L))
        assertEquals("148 MB", DeveloperCopy.size(148_000_000L))
    }

    @Test
    fun tappingARowDependsOnWhetherItsModelIsHere() {
        fun row(model: TranscriptionModelId, status: DeveloperModelRow.Status) = DeveloperModelRow(model, model.displayName, "1 MB", status, null)
        assertEquals(DeveloperPick.Select, developerPick(row(TranscriptionModelId.Qwen3_0_6B, DeveloperModelRow.Status.Installed)))
        assertEquals(DeveloperPick.Select, developerPick(row(TranscriptionModelId.Base, DeveloperModelRow.Status.Installed)))
        assertEquals(DeveloperPick.StartDownload, developerPick(row(TranscriptionModelId.Qwen3_1_7B, DeveloperModelRow.Status.Download)))
        // Whisper is downloaded in Settings › Transcription, never here: the row stays unselectable.
        assertEquals(DeveloperPick.WhisperDownloadInSettings, developerPick(row(TranscriptionModelId.Small, DeveloperModelRow.Status.Download)))
        // A running download is stopped with its Cancel button, not by tapping the row.
        assertEquals(DeveloperPick.Nothing, developerPick(row(TranscriptionModelId.Qwen3_0_6B, DeveloperModelRow.Status.Downloading)))
    }

    @Test
    fun theNoteUnderARowIsItsFailureThenTheBusyHintThenItsOwnNote() {
        fun row(model: TranscriptionModelId, note: String? = null) = DeveloperModelRow(model, model.displayName, "1 MB", DeveloperModelRow.Status.Download, note)
        val small = row(TranscriptionModelId.Qwen3_0_6B)
        val large = row(TranscriptionModelId.Qwen3_1_7B, note = "Unofficial build. May not load on this phone.")

        // While 0.6B downloads, a tap on 1.7B leaves the hint under 1.7B only.
        val busy = QwenDownloadState(downloading = TranscriptionModelId.Qwen3_0_6B, busyHintFor = TranscriptionModelId.Qwen3_1_7B)
        assertEquals(DeveloperNote("Another download is running.", isFailure = false), developerNote(large, busy))
        assertNull(developerNote(small, busy))
        // Once the run ends the hint is gone and the row's own note is back.
        assertEquals(DeveloperNote("Unofficial build. May not load on this phone.", isFailure = false), developerNote(large, QwenDownloadState()))

        val failed = QwenDownloadState(failedModel = TranscriptionModelId.Qwen3_0_6B, failure = "The download failed. Try again.")
        assertEquals(DeveloperNote("The download failed. Try again.", isFailure = true), developerNote(small, failed))
        assertEquals(DeveloperNote("Unofficial build. May not load on this phone.", isFailure = false), developerNote(large, failed))
    }

    /** The delete now removes the 1.7B only; the app's 0.6B is its transcription model. */
    @Test
    fun theDeleteSheetSaysTheAppsModelStays() {
        assertEquals(
            "Removes the Qwen3-ASR 1.7B files from this phone and turns the test model off. The app's own model and Whisper models stay.",
            DeveloperCopy.DELETE_MESSAGE,
        )
    }

    @Test
    fun theScreenExistsOnlyInADebugBuildWithTheTestCoordinator() {
        assertEquals(true, DeveloperCopy.isAvailable(isDebug = true, hasTestTranscription = true))
        assertEquals(false, DeveloperCopy.isAvailable(isDebug = false, hasTestTranscription = true))
        assertEquals(false, DeveloperCopy.isAvailable(isDebug = true, hasTestTranscription = false))
        assertEquals(false, DeveloperCopy.isAvailable(isDebug = false, hasTestTranscription = false))
    }

    @Test
    fun statusTextNamesTheStateAndThePercent() {
        assertEquals("Installed", DeveloperCopy.status(DeveloperModelRow.Status.Installed, 0.0))
        assertEquals("Download", DeveloperCopy.status(DeveloperModelRow.Status.Download, 0.0))
        assertEquals("Downloading 42%", DeveloperCopy.status(DeveloperModelRow.Status.Downloading, 0.424))
        assertEquals("Downloading 0%", DeveloperCopy.status(DeveloperModelRow.Status.Downloading, 0.0))
        assertEquals("Not on this phone. Whisper models are no longer downloaded.", DeveloperCopy.WHISPER_DOWNLOAD_HINT)
    }

    private val result = TestTranscriptResult("Qwen3-ASR 0.6B", "Kannst du mir bitte morgen das Buch mitbringen?", "de", 12.4, 3.1, 1_500_000_000L)

    @Test
    fun thePanelTextFollowsTheState() {
        val name = "Qwen3-ASR 0.6B"
        val loading = testPanelLines(TestTranscriptState.LoadingModel, name)
        assertEquals("Test · Qwen3-ASR 0.6B", loading.header)
        assertEquals("Loading model…", loading.body)
        assertNull(loading.detail)
        assertNull(loading.copyText)

        assertEquals("Transcribing…", testPanelLines(TestTranscriptState.Transcribing, name).body)

        val failed = testPanelLines(TestTranscriptState.Failed("This test model is not downloaded."), name)
        assertEquals("This test model is not downloaded.", failed.body)
        assertNull(failed.copyText)

        val done = testPanelLines(TestTranscriptState.Done(result), "ignored")
        assertEquals("Test · Qwen3-ASR 0.6B", done.header)
        assertEquals(result.text, done.body)
        assertEquals(result.summaryLine, done.detail)
        assertEquals(result.text + "\n" + result.summaryLine, done.copyText)
    }
}
