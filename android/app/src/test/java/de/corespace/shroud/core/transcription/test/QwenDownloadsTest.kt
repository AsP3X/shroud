package de.corespace.shroud.core.transcription.test

import de.corespace.shroud.core.net.ApiClient
import de.corespace.shroud.core.transcription.ModelFailureKind
import de.corespace.shroud.core.transcription.PinnedFile
import de.corespace.shroud.core.transcription.PinnedFileDownloader
import de.corespace.shroud.core.transcription.QwenModelSpec
import de.corespace.shroud.core.transcription.QwenModelStore
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.WhisperModelException
import de.corespace.shroud.testing.TempDirRule
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import kotlinx.coroutines.withTimeout
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import org.junit.After
import org.junit.Rule
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Collections
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/** The holder behind the Developer screen's downloads: one at a time, kept when the screen is left. */
class QwenDownloadsTest {
    @get:Rule
    val temp = TempDirRule()

    private val server = MockWebServer()
    private val selection = AtomicReference<TranscriptionModelId?>(null)
    private val installedOnDisk = AtomicBoolean(true)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val events = Collections.synchronizedList(ArrayList<String>())

    @After
    fun tearDown() {
        scope.cancel()
        server.close()
    }

    private fun downloads(
        install: suspend (TranscriptionModelId, (Double) -> Unit) -> Unit,
        deleteTestModels: suspend () -> Unit = { events += "deleteTestModels" },
    ) = QwenDownloads(install, deleteTestModels, scope, selection = { selection.get() }, isInstalled = { installedOnDisk.get() })

    private suspend fun QwenDownloads.await(what: String, test: (QwenDownloadState) -> Boolean) =
        withTimeout(10_000) { state.first(test) }.also { events += what }

    @Test
    fun aSuccessfulInstallReportsProgressThenSelectsTheModel() = runBlocking {
        val gate = CompletableDeferred<Unit>()
        val d = downloads(install = { _, progress -> progress(0.5); gate.await() })

        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed ${it.raw}" }
        val mid = d.await("half") { it.fraction == 0.5 }
        assertEquals(TranscriptionModelId.Qwen3_0_6B, mid.downloading)
        gate.complete(Unit)
        val done = d.await("idle") { it.downloading == null }

        assertEquals(QwenDownloadState(), done)
        assertTrue(events.contains("installed qwen3-0.6b"))
    }

    @Test
    fun aFailureShowsItsSentenceAndFreesTheRow() = runBlocking {
        val d = downloads(install = { _, _ -> throw WhisperModelException("not enough free space for the transcription model", kind = ModelFailureKind.NoSpace) })

        d.start(TranscriptionModelId.Qwen3_1_7B) { events += "installed" }
        val failed = d.await("failed") { it.failure != null }

        assertNull(failed.downloading)
        assertEquals(TranscriptionModelId.Qwen3_1_7B, failed.failedModel)
        assertEquals("Not enough free space for this model.", failed.failure)
        assertTrue("a failed download selects nothing", events.none { it.startsWith("installed") })
    }

    @Test
    fun aRealDownloaderAnswered404ShowsTheFixedSentenceNotTheStoresFragment() = runBlocking {
        server.start()
        server.dispatcher = object : mockwebserver3.Dispatcher() {
            override fun dispatch(request: mockwebserver3.RecordedRequest) = MockResponse.Builder().code(404).build()
        }
        val spec = QwenModelSpec(
            TranscriptionModelId.Qwen3_0_6B,
            "org/model",
            "r".repeat(40),
            listOf(PinnedFile("encoder.int8.onnx", 100, "0".repeat(64))),
        )
        val vad = QwenModelSpec(TranscriptionModelId.Qwen3_0_6B, "org/vad", "v".repeat(40), listOf(PinnedFile("silero_vad.onnx", 10, "0".repeat(64))))
        val store = QwenModelStore(
            directory = File(temp.noBackupFilesDir, QwenModelStore.DIRECTORY),
            downloader = PinnedFileDownloader(ApiClient.defaultHttpClient(), usableSpace = { Long.MAX_VALUE }),
            baseUrl = server.url("/").toString(),
            catalog = listOf(spec),
            vad = vad,
        )
        val d = downloads(install = { id, progress -> store.install(id, progress) })

        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed" }
        val failed = d.await("failed") { it.failure != null }

        assertEquals("The download failed. Try again.", failed.failure)
        assertTrue(events.none { it == "installed" })
    }

    @Test
    fun eachFailureKindHasItsFixedSentence() {
        fun sentence(kind: ModelFailureKind) = downloadFailureSentence(WhisperModelException("the model download failed (HTTP 404) https://x.example/a", kind = kind))
        assertEquals("Not enough free space for this model.", sentence(ModelFailureKind.NoSpace))
        assertEquals("The download failed. Try again.", sentence(ModelFailureKind.Http))
        assertEquals("The downloaded file was damaged. Try again.", sentence(ModelFailureKind.Integrity))
        assertEquals("The download was interrupted. Try again.", sentence(ModelFailureKind.Network))
        assertEquals("The download failed. Try again.", sentence(ModelFailureKind.Other))
        assertEquals("The download failed. Try again.", downloadFailureSentence(IllegalStateException("https://secret.example/path /data/x")))
    }

    @Test
    fun theDownloaderSetsTheKindAtEachThrowSite() = runBlocking {
        // Too little space.
        val dir = File(temp.noBackupFilesDir, "kinds").apply { mkdirs() }
        val pinned = PinnedFile("f.bin", 100, "0".repeat(64))
        val noSpace = runCatching { PinnedFileDownloader(ApiClient.defaultHttpClient(), usableSpace = { 0L }).fetch("http://127.0.0.1:1/f", File(dir, "f.bin"), pinned) {} }.exceptionOrNull()
        assertEquals(ModelFailureKind.NoSpace, (noSpace as WhisperModelException).kind)
        // Wrong checksum for a complete body.
        server.start()
        server.enqueue(MockResponse.Builder().code(200).body("x".repeat(100)).build())
        val bad = runCatching { PinnedFileDownloader(ApiClient.defaultHttpClient(), usableSpace = { Long.MAX_VALUE }).fetch(server.url("/f").toString(), File(dir, "g.bin"), pinned) {} }.exceptionOrNull()
        assertEquals(ModelFailureKind.Integrity, (bad as WhisperModelException).kind)
        // A refused connection.
        val refused = runCatching { PinnedFileDownloader(ApiClient.defaultHttpClient(), usableSpace = { Long.MAX_VALUE }).fetch("http://127.0.0.1:1/f", File(dir, "h.bin"), pinned) {} }.exceptionOrNull()
        assertEquals(ModelFailureKind.Network, (refused as WhisperModelException).kind)
    }

    @Test
    fun anOtherFailureShowsAGenericSentenceNeverTheExceptionText() = runBlocking {
        val d = downloads(install = { _, _ -> error("https://secret.example/path") })

        d.start(TranscriptionModelId.Qwen3_0_6B) {}
        val failed = d.await("failed") { it.failure != null }

        assertEquals("The download failed. Try again.", failed.failure)
        assertTrue(failed.failure!!.none { it == '/' })
    }

    @Test
    fun aSecondStartWhileOneRunsDoesNothing() = runBlocking {
        val gate = CompletableDeferred<Unit>()
        var installs = 0
        val d = downloads(install = { _, _ -> installs++; gate.await() })

        d.start(TranscriptionModelId.Qwen3_0_6B) {}
        d.await("running") { it.downloading != null }
        d.start(TranscriptionModelId.Qwen3_1_7B) {}
        gate.complete(Unit)
        d.await("idle") { it.downloading == null }

        assertEquals(1, installs)
    }

    @Test
    fun cancelStopsTheDownloadAndSaysSo() = runBlocking {
        val d = downloads(install = { _, _ -> CompletableDeferred<Unit>().await() })

        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed" }
        d.await("running") { it.downloading != null }
        d.cancel()
        val cancelled = d.await("cancelled") { it.failure != null }

        assertNull(cancelled.downloading)
        assertEquals(QwenDownloads.CANCELLED, cancelled.failure)
        assertTrue(events.none { it == "installed" })
    }

    @Test
    fun aCancelBeforeTheDownloadFirstRunsStillSaysSoAndFreesTheRow() {
        // A dispatcher that is never advanced before the cancel: the job is started but its body has
        // not run, so only its completion can write the end state.
        val scheduler = TestCoroutineScheduler()
        val testScope = CoroutineScope(SupervisorJob() + StandardTestDispatcher(scheduler))
        var installs = 0
        val d = QwenDownloads({ _, _ -> installs++ }, {}, testScope, selection = { null }, isInstalled = { true })

        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed" }
        assertEquals(TranscriptionModelId.Qwen3_0_6B, d.state.value.downloading)
        d.cancel()
        scheduler.advanceUntilIdle()

        val state = d.state.value
        assertNull("the row is not stuck on Downloading", state.downloading)
        assertEquals(TranscriptionModelId.Qwen3_0_6B, state.failedModel)
        assertEquals(QwenDownloads.CANCELLED, state.failure)
        assertEquals(0, installs)
        // The row can be tapped again: a new start runs.
        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed" }
        scheduler.advanceUntilIdle()
        assertEquals(1, installs)
        assertEquals(QwenDownloadState(), d.state.value)
        testScope.cancel()
    }

    @Test
    fun aSecondTapAfterAFailureRetries() = runBlocking {
        var attempt = 0
        val d = downloads(install = { _, _ -> if (attempt++ == 0) throw WhisperModelException("offline", kind = ModelFailureKind.Network) })

        d.start(TranscriptionModelId.Qwen3_0_6B) {}
        d.await("failed") { it.failure != null }
        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed" }
        d.await("ok") { it == QwenDownloadState() }

        assertEquals(2, attempt)
        assertTrue(events.contains("installed"))
    }

    @Test
    fun aFinishedDownloadDoesNotOverrideAChoiceMadeMeanwhile() = runBlocking {
        val gate = CompletableDeferred<Unit>()
        val d = downloads(install = { _, _ -> gate.await() })

        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed" }
        d.await("running") { it.downloading != null }
        selection.set(TranscriptionModelId.Base) // the user picked another model while it ran
        gate.complete(Unit)
        d.await("idle") { it.downloading == null }

        assertTrue("the newer choice stands", events.none { it == "installed" })
    }

    @Test
    fun aFinishedDownloadStillSelectsWhenNothingChanged() = runBlocking {
        selection.set(TranscriptionModelId.Base)
        val gate = CompletableDeferred<Unit>()
        val d = downloads(install = { _, _ -> gate.await() })

        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed" }
        d.await("running") { it.downloading != null }
        gate.complete(Unit)
        d.await("idle") { it.downloading == null }

        assertTrue(events.contains("installed"))
    }

    @Test
    fun aDownloadWhoseFilesAreGoneIsNotSelected() = runBlocking {
        val gate = CompletableDeferred<Unit>()
        val d = downloads(install = { _, _ -> gate.await() })

        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed" }
        d.await("running") { it.downloading != null }
        installedOnDisk.set(false) // a delete landed as the install returned
        gate.complete(Unit)
        d.await("idle") { it.downloading == null }

        assertTrue(events.none { it == "installed" })
    }

    @Test
    fun theBackgroundDeleteRunsToTheEndWithoutAScreenAndTurnsTheModelOffAfterTheStop() = runBlocking {
        val done = CompletableDeferred<Unit>()
        val d = downloads(
            install = { _, _ ->
                try {
                    CompletableDeferred<Unit>().await()
                } finally {
                    events += "install ended"
                }
            },
        )
        d.start(TranscriptionModelId.Qwen3_0_6B) {}
        d.await("running") { it.downloading != null }

        d.deleteTestModelsInBackground(onStopped = { events += "off" }, onDone = { events += "done"; done.complete(Unit) })
        withTimeout(10_000) { done.await() }

        assertEquals(listOf("running", "install ended", "off", "deleteTestModels", "done"), events.toList())
        assertEquals(QwenDownloadState(), d.state.value)
    }

    @Test
    fun aSecondStartWhileOneRunsLeavesAHintForThatModelUntilTheRunEnds() = runBlocking {
        val gate = CompletableDeferred<Unit>()
        val d = downloads(install = { _, progress -> progress(0.25); gate.await() })

        d.start(TranscriptionModelId.Qwen3_0_6B) {}
        d.await("running") { it.downloading != null }
        d.start(TranscriptionModelId.Qwen3_1_7B) {}
        val hinted = d.await("hint") { it.busyHintFor != null }
        assertEquals(TranscriptionModelId.Qwen3_1_7B, hinted.busyHintFor)
        assertEquals(TranscriptionModelId.Qwen3_0_6B, hinted.downloading)
        // Progress keeps the hint.
        assertEquals(TranscriptionModelId.Qwen3_1_7B, d.state.value.busyHintFor)

        gate.complete(Unit)
        val done = d.await("idle") { it.downloading == null }
        assertNull(done.busyHintFor)
    }
}
