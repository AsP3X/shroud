package de.corespace.shroud.core.transcription

import de.corespace.shroud.core.transcription.test.TimedEngine
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.io.IOException

/**
 * [SherpaQwenEngine]'s model download and its two instances, against a fake [QwenModelFiles]. No
 * sherpa-onnx object is built: every case here ends before the native load, and the
 * download-then-load decision is [SherpaQwenEngine.ensureInstalled], tested on its own.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class SherpaQwenEngineTest {
    private class FakeFiles(var installed: Boolean = false) : QwenModelFiles {
        val installs = mutableListOf<TranscriptionModelId>()
        var failure: Exception? = null
        var gate: CompletableDeferred<Unit>? = null

        override fun isInstalled(id: TranscriptionModelId) = installed
        override fun directory(id: TranscriptionModelId) = File("unused")
        override fun vadFile() = File("unused")

        override suspend fun install(id: TranscriptionModelId, progress: (Double) -> Unit) {
            installs += id
            progress(0.25)
            gate?.await()
            failure?.let { throw it }
            progress(1.0)
            installed = true
        }
    }

    private fun engine(files: QwenModelFiles, downloads: Boolean) =
        SherpaQwenEngine(files, Dispatchers.Unconfined, SherpaQwenEngine.ENGINE_ID, downloads)

    @Test
    fun aMissingModelIsDownloadedWithProgressWhenTheInstanceDownloads() = runTest {
        val files = FakeFiles()
        val progress = mutableListOf<Double>()
        SherpaQwenEngine.ensureInstalled(TranscriptionModelId.Qwen3_0_6B, files, downloads = true) { progress += it }
        assertEquals(listOf(TranscriptionModelId.Qwen3_0_6B), files.installs)
        assertEquals(listOf(0.25, 1.0), progress)
        assertTrue(files.installed)
    }

    @Test
    fun anInstalledModelIsNeitherDownloadedNorReported() = runTest {
        val files = FakeFiles(installed = true)
        val progress = mutableListOf<Double>()
        SherpaQwenEngine.ensureInstalled(TranscriptionModelId.Qwen3_0_6B, files, downloads = true) { progress += it }
        assertTrue(files.installs.isEmpty())
        assertTrue(progress.isEmpty())
    }

    @Test
    fun theTestInstanceAnswersNotDownloadedAndNeverInstalls() = runTest {
        val files = FakeFiles()
        try {
            engine(files, downloads = false).prepare(TranscriptionModelId.Qwen3_1_7B) {}
            fail("expected ModelUnavailable")
        } catch (e: TranscriptionEngineError.ModelUnavailable) {
            assertEquals(TranscriptionEngineError.MODEL_UNAVAILABLE, e.message)
        }
        assertTrue(files.installs.isEmpty())
    }

    @Test
    fun aFailedDownloadIsModelUnavailable() = runTest {
        val files = FakeFiles().apply { failure = WhisperModelException("broke off", kind = ModelFailureKind.Network) }
        try {
            engine(files, downloads = true).prepare(TranscriptionModelId.Qwen3_0_6B) {}
            fail("expected ModelUnavailable")
        } catch (e: TranscriptionEngineError.ModelUnavailable) {
            assertEquals(TranscriptionEngineError.MODEL_UNAVAILABLE, e.message)
        }
        assertEquals(listOf(TranscriptionModelId.Qwen3_0_6B), files.installs)
        assertFalse(files.installed)
    }

    @Test
    fun aDownloadOutOfSpaceSaysSoInsteadOfBlamingTheConnection() = runTest {
        val files = FakeFiles().apply { failure = WhisperModelException("no room", kind = ModelFailureKind.NoSpace) }
        try {
            engine(files, downloads = true).prepare(TranscriptionModelId.Qwen3_0_6B) {}
            fail("expected NoSpace")
        } catch (e: TranscriptionEngineError.NoSpace) {
            assertEquals("Not enough free space for the speech model. It needs about 1 GB.", e.message)
        }
        assertFalse(files.installed)
    }

    @Test
    fun aColdLoadOfAnInstalledModelReportsNoDownloadProgress() = runTest {
        val files = FakeFiles(installed = true)
        val progress = mutableListOf<Double>()
        var loads = 0
        val engine = SherpaQwenEngine(
            files, Dispatchers.Unconfined, SherpaQwenEngine.ENGINE_ID, downloadsMissingModel = true,
            loader = { model -> loads += 1; IdleRuntime(model) },
        )
        engine.prepare(TranscriptionModelId.Qwen3_0_6B) { progress += it }
        assertEquals(1, loads)
        assertTrue("no 100 % flash without a download: $progress", progress.isEmpty())
    }

    @Test
    fun aDownloadReportsOnlyTheInstallsOwnProgress() = runTest {
        val files = FakeFiles()
        val progress = mutableListOf<Double>()
        val engine = SherpaQwenEngine(
            files, Dispatchers.Unconfined, SherpaQwenEngine.ENGINE_ID, downloadsMissingModel = true,
            loader = { model -> IdleRuntime(model) },
        )
        engine.prepare(TranscriptionModelId.Qwen3_0_6B) { progress += it }
        assertEquals(listOf(0.25, 1.0), progress)
    }

    /** A loaded model that is never asked to decode. */
    private class IdleRuntime(override val model: TranscriptionModelId) : QwenRuntime {
        override fun resetVad() = Unit
        override fun acceptWindow(samples: FloatArray) = Unit
        override fun flushVad() = Unit
        override fun popSegment(): Pair<Long, Int>? = null
        override fun decode(samples: FloatArray, language: String?) = ""
        override fun release() = Unit
    }

    @Test
    fun anyOtherInstallFailureIsModelUnavailableToo() = runTest {
        val files = FakeFiles().apply { failure = IOException("disk") }
        try {
            SherpaQwenEngine.ensureInstalled(TranscriptionModelId.Qwen3_0_6B, files, downloads = true, progress = null)
            fail("expected ModelUnavailable")
        } catch (_: TranscriptionEngineError.ModelUnavailable) {
        }
    }

    @Test
    fun cancellingTheCallerCancelsTheDownload() = runTest {
        val files = FakeFiles().apply { gate = CompletableDeferred() }
        val prepare = async(start = CoroutineStart.UNDISPATCHED) {
            engine(files, downloads = true).prepare(TranscriptionModelId.Qwen3_0_6B) {}
        }
        runCurrent()
        prepare.cancel()
        try {
            prepare.await()
            fail("expected cancellation")
        } catch (_: TranscriptionEngineError) {
            fail("cancellation was reported as an engine error")
        } catch (_: CancellationException) {
        }
        assertFalse(files.installed)
    }

    @Test
    fun aWhisperModelIsRefusedBeforeAnyDownload() = runTest {
        val files = FakeFiles()
        try {
            engine(files, downloads = true).prepare(TranscriptionModelId.Base) {}
            fail("expected ModelUnavailable")
        } catch (_: TranscriptionEngineError.ModelUnavailable) {
        }
        assertTrue(files.installs.isEmpty())
    }

    @Test
    fun theAppAndTheTestPathHaveTheirOwnIdsAndOnlyTheAppDownloads() = runTest {
        val files = FakeFiles()
        val app = SherpaQwenEngine.forApp(files, loadInFlight = null) { null }
        val test = SherpaQwenEngine.forTestPath(files, loadInFlight = null) { null }
        assertEquals("sherpa-qwen3", app.id)
        assertEquals("sherpa-qwen3-test", test.id)
        // The timing wrapper of the test path reports the wrapped engine's id, so its ready marker is its own.
        assertEquals("sherpa-qwen3-test", TimedEngine(test) { 0L }.id)
        try {
            test.prepare(TranscriptionModelId.Qwen3_0_6B) {}
            fail("expected ModelUnavailable")
        } catch (_: TranscriptionEngineError.ModelUnavailable) {
        }
        assertTrue("the test path never downloads", files.installs.isEmpty())
        assertTrue(app.downloadsMissingModel)
        assertFalse(test.downloadsMissingModel)
    }
}
