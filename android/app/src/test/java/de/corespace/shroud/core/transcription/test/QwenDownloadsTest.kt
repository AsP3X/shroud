package de.corespace.shroud.core.transcription.test

import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.WhisperModelException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Collections

/** The holder behind the Developer screen's downloads: one at a time, kept when the screen is left. */
class QwenDownloadsTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val events = Collections.synchronizedList(ArrayList<String>())

    @After
    fun tearDown() = scope.cancel()

    private fun downloads(
        install: suspend (TranscriptionModelId, (Double) -> Unit) -> Unit,
        deleteAll: suspend () -> Unit = { events += "deleteAll" },
    ) = QwenDownloads(install, deleteAll, scope)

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
        val d = downloads(install = { _, _ -> throw WhisperModelException("Not enough free space.") })

        d.start(TranscriptionModelId.Qwen3_1_7B) { events += "installed" }
        val failed = d.await("failed") { it.failure != null }

        assertNull(failed.downloading)
        assertEquals(TranscriptionModelId.Qwen3_1_7B, failed.failedModel)
        assertEquals("Not enough free space.", failed.failure)
        assertTrue("a failed download selects nothing", events.none { it.startsWith("installed") })
    }

    @Test
    fun anOtherFailureShowsAGenericSentenceNeverTheExceptionText() = runBlocking {
        val d = downloads(install = { _, _ -> error("https://secret.example/path") })

        d.start(TranscriptionModelId.Qwen3_0_6B) {}
        val failed = d.await("failed") { it.failure != null }

        assertEquals(QwenDownloads.GENERIC_FAILURE, failed.failure)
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
    fun aSecondTapAfterAFailureRetries() = runBlocking {
        var attempt = 0
        val d = downloads(install = { _, _ -> if (attempt++ == 0) throw WhisperModelException("offline") })

        d.start(TranscriptionModelId.Qwen3_0_6B) {}
        d.await("failed") { it.failure != null }
        d.start(TranscriptionModelId.Qwen3_0_6B) { events += "installed" }
        d.await("ok") { it == QwenDownloadState() }

        assertEquals(2, attempt)
        assertTrue(events.contains("installed"))
    }

    @Test
    fun deleteAllStopsAndJoinsTheDownloadBeforeDeleting() = runBlocking {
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
        d.deleteAllModels()

        assertEquals(listOf("running", "install ended", "deleteAll"), events.toList())
        assertEquals(QwenDownloadState(), d.state.value)
    }
}
