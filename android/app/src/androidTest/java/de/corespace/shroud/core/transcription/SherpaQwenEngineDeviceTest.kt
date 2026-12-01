package de.corespace.shroud.core.transcription

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

/**
 * [SherpaQwenEngine] on a device: the debug-only Qwen3-ASR engine loads the 0.6B model through
 * sherpa-onnx, segments with the Silero VAD and decodes.
 *
 * The model is not downloaded here. Tests that need it skip themselves unless the 0.6B and the
 * VAD are already in the app's `noBackupFilesDir/qwen3-asr/` (placed with `adb` or by the app's
 * download). The speech is the 60 s German LibriVox clip `whisper/de-grimm-60s.wav` the Whisper
 * benchmark uses, so the VAD has to cut it into several segments.
 */
@RunWith(AndroidJUnit4::class)
class SherpaQwenEngineDeviceTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val store = QwenModelStore(
        File(instrumentation.targetContext.noBackupFilesDir, QwenModelStore.DIRECTORY),
        PinnedFileDownloader(OkHttpClient()),
    )
    private val engine = SherpaQwenEngine(store)

    @After
    fun freeTheModel() = runBlocking { engine.release() }

    @Test
    fun transcribesABundledGermanClip() {
        assumeTrue("Qwen3-ASR 0.6B is not on this device", store.isInstalled(TranscriptionModelId.Qwen3_0_6B))
        val out = runBlocking {
            engine.prepare(TranscriptionModelId.Qwen3_0_6B)
            engine.transcribe(fixturePcm16k("de-grimm-60s"), TranscriptionRequest.voiceNote())
        }
        assertTrue("empty transcript", out.text.isNotBlank())
        // The 1.7B model leaks its prompt header on short pieces; QwenOutput strips it.
        assertTrue("leaked <asr_text>", !out.text.contains("<asr_text>"))
        assertTrue("leaked language header", !out.text.contains("language German"))
        assertNull(out.language)
        assertNull(out.languageProbability)
    }

    @Test
    fun aPinnedLanguageIsReportedBack() {
        assumeTrue("Qwen3-ASR 0.6B is not on this device", store.isInstalled(TranscriptionModelId.Qwen3_0_6B))
        val out = runBlocking {
            engine.prepare(TranscriptionModelId.Qwen3_0_6B)
            engine.transcribe(Pcm16k.head(fixturePcm16k("de-grimm-60s"), 10.0), TranscriptionRequest.voiceNote(language = "de"))
        }
        assertTrue("empty transcript", out.text.isNotBlank())
        assertEquals("de", out.language)
    }

    @Test
    fun silenceGivesEmptyTextNotAnError() {
        assumeTrue("Qwen3-ASR 0.6B is not on this device", store.isInstalled(TranscriptionModelId.Qwen3_0_6B))
        val out = runBlocking {
            engine.prepare(TranscriptionModelId.Qwen3_0_6B)
            engine.transcribe(FloatArray(5 * Pcm16k.SAMPLE_RATE), TranscriptionRequest.voiceNote())
        }
        assertEquals("", out.text)
    }

    @Test
    fun refusesAWhisperModel() {
        try {
            runBlocking { engine.prepare(TranscriptionModelId.Base) }
            fail("prepare(Base) should refuse")
        } catch (_: TranscriptionEngineError.ModelUnavailable) {
        }
    }

    private fun fixturePcm16k(name: String): FloatArray =
        Pcm16k.fromWav(instrumentation.context.assets.open("whisper/$name.wav").use { it.readBytes() })
}
