package de.corespace.shroud.core.transcription

import de.corespace.shroud.core.net.ApiClient
import de.corespace.shroud.testing.TempDirRule
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.security.MessageDigest
import kotlin.random.Random

/** The Qwen model store against a MockWebServer standing in for Hugging Face; tiny fakes stand in for the weights. */
class QwenModelStoreTest {
    @get:Rule
    val temp = TempDirRule()

    private val server = MockWebServer()
    private lateinit var directory: File

    private val encoder = Random(1).nextBytes(30_000)
    private val decoder = Random(2).nextBytes(50_000)
    private val vocab = Random(3).nextBytes(2_000)
    private val vadBytes = Random(4).nextBytes(10_000)

    private val model = QwenModelSpec(
        TranscriptionModelId.Qwen3_0_6B,
        "org/model",
        "r".repeat(40),
        listOf(pinned("encoder.int8.onnx", encoder), pinned("decoder.int8.onnx", decoder), pinned("tokenizer/vocab.json", vocab)),
    )
    private val vad = QwenModelSpec(TranscriptionModelId.Qwen3_0_6B, "org/vad", "v".repeat(40), listOf(pinned("silero_vad.onnx", vadBytes)))
    private val contents = mapOf(
        "/org/model/resolve/${model.revision}/encoder.int8.onnx" to encoder,
        "/org/model/resolve/${model.revision}/decoder.int8.onnx" to decoder,
        "/org/model/resolve/${model.revision}/tokenizer/vocab.json" to vocab,
        "/org/vad/resolve/${vad.revision}/silero_vad.onnx" to vadBytes,
    )

    @Before
    fun setUp() {
        server.start()
        directory = File(temp.noBackupFilesDir, QwenModelStore.DIRECTORY)
    }

    @After
    fun tearDown() = server.close()

    private fun pinned(path: String, content: ByteArray) = PinnedFile(
        path,
        content.size.toLong(),
        MessageDigest.getInstance("SHA-256").digest(content).joinToString("") { "%02x".format(it) },
    )

    private fun store(space: Long = Long.MAX_VALUE, spec: QwenModelSpec = model) = QwenModelStore(
        directory = directory,
        downloader = PinnedFileDownloader(ApiClient.defaultHttpClient(), usableSpace = { space }),
        baseUrl = server.url("/").toString(),
        catalog = listOf(spec),
        vad = vad,
    )

    private fun serve(vararg overrides: Pair<String, ByteArray>) {
        val map = contents + overrides
        server.dispatcher = object : mockwebserver3.Dispatcher() {
            override fun dispatch(request: mockwebserver3.RecordedRequest): MockResponse {
                val body = map[request.url.encodedPath] ?: return MockResponse.Builder().code(404).build()
                return MockResponse.Builder().code(200).body(Buffer().write(body)).build()
            }
        }
    }

    @Test
    fun everyCatalogueFileIsPinned() {
        (QwenModelCatalog.models + QwenModelCatalog.vad).forEach { spec ->
            assertTrue(spec.revision.matches(Regex("[0-9a-f]{40}")))
            assertTrue(spec.files.isNotEmpty())
            spec.files.forEach {
                assertTrue(it.sizeBytes > 0)
                assertTrue(it.sha256.matches(Regex("[0-9a-f]{64}")))
            }
        }
        assertEquals(987_015_347L, QwenModelCatalog.spec(TranscriptionModelId.Qwen3_0_6B)!!.totalBytes)
        assertEquals(2_404_222_421L, QwenModelCatalog.spec(TranscriptionModelId.Qwen3_1_7B)!!.totalBytes)
        assertEquals(null, QwenModelCatalog.spec(TranscriptionModelId.Base))
    }

    @Test
    fun installPutsEveryFileInPlaceAndReportsInstalled() = runBlocking {
        serve()
        val store = store()
        assertFalse(store.isInstalled(model.id))
        val fractions = mutableListOf<Double>()

        store.install(model.id) { fractions += it }

        assertTrue(store.isInstalled(model.id))
        assertEquals(File(directory, "qwen3-0.6b"), store.directory(model.id))
        assertEquals(File(directory, "vad/silero_vad.onnx"), store.vadFile())
        assertTrue(File(store.directory(model.id), "tokenizer/vocab.json").readBytes().contentEquals(vocab))
        assertTrue(store.vadFile().readBytes().contentEquals(vadBytes))
        assertEquals(1.0, fractions.last(), 0.0)
        assertEquals("progress only grows", fractions, fractions.sorted())
        assertEquals("the VAD is fetched first", "/org/vad/resolve/${vad.revision}/silero_vad.onnx", server.takeRequest().url.encodedPath)
        assertTrue(temp.listFiles().none { it.endsWith(".part") })
    }

    @Test
    fun installIsRepeatableAndSkipsFilesInPlace() = runBlocking {
        serve()
        store().install(model.id) {}
        val requests = server.requestCount

        store().install(model.id) {}

        assertEquals(requests, server.requestCount)
    }

    @Test
    fun aFileWithDifferentBytesFailsAndLeavesNothingInPlace() = runBlocking {
        val wrong = decoder.copyOf().also { it[0] = (it[0] + 1).toByte() }
        serve("/org/model/resolve/${model.revision}/decoder.int8.onnx" to wrong)
        val store = store()

        try {
            store.install(model.id) {}
            fail("expected a checksum failure")
        } catch (expected: WhisperModelException) {
            assertTrue(expected.message!!.contains("checksum"))
        }

        assertFalse(File(store.directory(model.id), "decoder.int8.onnx").exists())
        assertFalse(File(store.directory(model.id), "decoder.int8.onnx.part").exists())
        assertFalse(store.isInstalled(model.id))
    }

    @Test
    fun aShortFileFailsVerification() = runBlocking {
        serve("/org/model/resolve/${model.revision}/decoder.int8.onnx" to decoder.copyOf(decoder.size - 10))
        val store = store()

        try {
            store.install(model.id) {}
            fail("expected a failure")
        } catch (expected: WhisperModelException) {
            assertTrue(expected.message!!.contains("ended early"))
        }

        assertFalse(File(store.directory(model.id), "decoder.int8.onnx").exists())
        assertFalse(store.isInstalled(model.id))
    }

    @Test
    fun anInterruptedDownloadResumesFromThePartFile() = runBlocking {
        val target = File(directory, "qwen3-0.6b/decoder.int8.onnx")
        target.parentFile!!.mkdirs()
        File(target.path + ".part").writeBytes(decoder.copyOf(20_000))
        val requested = mutableListOf<String?>()
        server.dispatcher = object : mockwebserver3.Dispatcher() {
            override fun dispatch(request: mockwebserver3.RecordedRequest): MockResponse {
                val body = contents[request.url.encodedPath] ?: return MockResponse.Builder().code(404).build()
                if (request.url.encodedPath.endsWith("decoder.int8.onnx")) {
                    requested += request.headers["Range"]
                    return MockResponse.Builder().code(206)
                        .addHeader("Content-Range", "bytes 20000-49999/50000")
                        .body(Buffer().write(body.copyOfRange(20_000, body.size))).build()
                }
                return MockResponse.Builder().code(200).body(Buffer().write(body)).build()
            }
        }

        store().install(model.id) {}

        assertEquals(listOf<String?>("bytes=20000-"), requested)
        assertTrue(target.readBytes().contentEquals(decoder))
    }

    @Test
    fun tooLittleSpaceFailsBeforeAnyRequest() = runBlocking {
        serve()
        try {
            store(space = 0).install(model.id) {}
            fail("expected a refusal")
        } catch (expected: WhisperModelException) {
            assertTrue(expected.message!!.contains("free space"))
        }
        assertEquals(0, server.requestCount)
    }

    @Test
    fun deleteAllRemovesModelsAndVad() = runBlocking {
        serve()
        val store = store()
        store.install(model.id) {}
        File(store.directory(model.id), "x.onnx.part").writeBytes(byteArrayOf(1))

        store.deleteAll()

        assertFalse(directory.exists())
        assertFalse(store.isInstalled(model.id))
    }

    /** Settings › Developer's delete: the 1.7B test model goes; the app's 0.6B and the VAD stay. */
    @Test
    fun deletingOneModelLeavesTheOtherAndTheVad() = runBlocking {
        serve()
        val large = model.copy(id = TranscriptionModelId.Qwen3_1_7B)
        val store = QwenModelStore(
            directory = directory,
            downloader = PinnedFileDownloader(ApiClient.defaultHttpClient(), usableSpace = { Long.MAX_VALUE }),
            baseUrl = server.url("/").toString(),
            catalog = listOf(model, large),
            vad = vad,
        )
        store.install(model.id) {}
        store.install(large.id) {}
        File(store.directory(large.id), "decoder.int8.onnx.part").writeBytes(byteArrayOf(1))
        assertTrue(store.isInstalled(large.id))

        store.delete(TranscriptionModelId.Qwen3_1_7B)

        assertFalse(store.directory(TranscriptionModelId.Qwen3_1_7B).exists())
        assertFalse(store.isInstalled(TranscriptionModelId.Qwen3_1_7B))
        assertTrue(store.isInstalled(TranscriptionModelId.Qwen3_0_6B))
        assertTrue(store.vadFile().isFile)
    }

    @Test
    fun deleteAllWaitsForARunningInstall() = runBlocking {
        val atDecoder = CountDownLatch(1)
        val release = CountDownLatch(1)
        server.dispatcher = object : mockwebserver3.Dispatcher() {
            override fun dispatch(request: mockwebserver3.RecordedRequest): MockResponse {
                val path = request.url.encodedPath
                if (path.endsWith("decoder.int8.onnx")) {
                    atDecoder.countDown()
                    release.await(20, TimeUnit.SECONDS)
                }
                val body = contents[path] ?: return MockResponse.Builder().code(404).build()
                return MockResponse.Builder().code(200).body(Buffer().write(body)).build()
            }
        }
        val store = store()
        val install = launch(Dispatchers.IO) { store.install(model.id) {} }
        assertTrue(atDecoder.await(20, TimeUnit.SECONDS))
        val delete = launch(Dispatchers.IO) { store.deleteAll() }

        delay(400)
        assertTrue("delete waits for the install's lock", delete.isActive)
        assertTrue("nothing is removed under a running install", store.vadFile().exists())

        release.countDown()
        install.join()
        delete.join()
        assertFalse(directory.exists())
        assertFalse(store.isInstalled(model.id))
    }

    @Test
    fun installNeverWritesIntoTheWhisperDirectory() = runBlocking {
        serve()
        val whisper = File(temp.noBackupFilesDir, WhisperModelStore.DIRECTORY).apply { mkdirs() }

        store().install(model.id) {}

        assertEquals(emptyList<String>(), whisper.list()!!.toList())
        assertTrue(temp.listFiles().all { it.startsWith("no_backup/${QwenModelStore.DIRECTORY}/") })
    }

    @Test
    fun aCatalogueFileOutsideTheModelFolderIsRefused() {
        val folder = File("/models/qwen")
        assertEquals(File(folder, "tokenizer/vocab.json"), QwenModelStore.resolve(folder, "tokenizer/vocab.json"))
        listOf("/etc/passwd", "../x.onnx", "tokenizer/../../x", "a\\..\\b", "").forEach {
            try {
                QwenModelStore.resolve(folder, it)
                fail("expected a refusal of '$it'")
            } catch (expected: IllegalArgumentException) {
                // refused
            }
        }
    }

    @Test
    fun aModelOutsideTheCatalogueIsRefused() = runBlocking {
        try {
            store().install(TranscriptionModelId.Base) {}
            fail("expected a refusal")
        } catch (expected: IllegalArgumentException) {
            assertFalse(store().isInstalled(TranscriptionModelId.Base))
        }
    }
}
