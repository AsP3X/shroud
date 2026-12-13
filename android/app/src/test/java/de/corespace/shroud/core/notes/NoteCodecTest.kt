package de.corespace.shroud.core.notes

import de.corespace.shroud.core.model.Bytes
import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.model.ReceiptStatus
import de.corespace.shroud.core.net.wire.Icu4jTextUnitsRule
import de.corespace.shroud.core.net.wire.LinkPreview
import de.corespace.shroud.core.net.wire.MessageReplyReference
import de.corespace.shroud.core.net.wire.MessageTextPayload
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.time.Instant
import java.util.UUID

class NoteCodecTest {
    // The reply snippet clamp counts graphemes, which needs ICU outside a device.
    @get:Rule
    val textUnits = Icu4jTextUnitsRule()

    @Test
    fun stripLegacyTodoOnlyExactMarker() {
        assertEquals("Buy milk", NoteCodec.stripLegacyTodo("[todo:0]Buy milk"))
        assertEquals("Done", NoteCodec.stripLegacyTodo("[todo:1]Done"))
        assertEquals("[todo:2]x", NoteCodec.stripLegacyTodo("[todo:2]x"))
        assertEquals("Buy [todo:0]", NoteCodec.stripLegacyTodo("Buy [todo:0]"))
    }

    @Test
    fun noteDataReadsNKey() {
        val n = NoteCodec.noteData("""{"t":"text","c":"hi","n":{"pin":true}}""")
        assertEquals(1, n?.size)
        assertEquals(JsonPrimitive(true), n?.get("pin"))
        assertNull(NoteCodec.noteData("""{"t":"text","c":"hi"}"""))
        assertNull(NoteCodec.noteData("plain"))
        assertNull(NoteCodec.noteData("""{"t":"text","c":"hi","n":[1]}"""))
    }

    @Test
    fun textPayloadIgnoresNKey() {
        val parsed = MessageTextPayload.parse("""{"t":"text","c":"hi","n":{"x":1}}""")
        assertEquals("hi", parsed.body)
        assertNull(parsed.replyTo)
    }

    @Test
    fun fromServerRekeysAndStrips() {
        val me = UUID.randomUUID()
        val id = UUID.randomUUID()
        val message = ChatMessage(
            id = id, peerUserId = me, senderUserId = me, text = "[todo:1]x",
            createdAt = Instant.ofEpochSecond(1_000), createdAtWire = "wire",
            isMine = false, receipt = ReceiptStatus.Sending, kind = ChatMessageKind.Text,
            sendError = "boom", pendingSync = true,
        )
        val out = NoteCodec.fromServer(message)
        assertEquals(NotesIdentity.STORE_KEY, out.peerUserId)
        assertEquals(id, out.id)
        assertEquals("x", out.text)
        assertTrue(out.isMine)
        assertEquals(ReceiptStatus.Sent, out.receipt)
        assertEquals(ChatMessageKind.Text, out.kind)
        assertEquals("wire", out.createdAtWire)
        assertNull(out.sendError)
        assertEquals(false, out.pendingSync)

        val image = message.copy(id = UUID.randomUUID(), text = "[todo:0]Photo", kind = ChatMessageKind.Image)
        assertEquals("[todo:0]Photo", NoteCodec.fromServer(image).text)
    }

    @Test
    fun fromServerKeepsPassThroughFields() {
        val me = UUID.randomUUID()
        val reply = MessageReplyReference(UUID.randomUUID(), me, MessageReplyReference.Kind.Text, "quoted")
        val preview = LinkPreview(url = "https://example.com", title = "Example")
        val media = UUID.randomUUID()
        val waveform = Bytes.of(byteArrayOf(1, 2, 3))
        val message = ChatMessage(
            id = UUID.randomUUID(), peerUserId = me, senderUserId = me, text = "note",
            createdAt = Instant.ofEpochSecond(5), isMine = true, kind = ChatMessageKind.Voice,
            mediaObjectId = media, imageWidth = 10, imageHeight = 20, hasFullMedia = true,
            mediaByteCount = 99L, fileName = "a.pdf", pageCount = 3, durationMs = 4_200,
            voiceWaveform = waveform, transcript = "hello", replyTo = reply, linkPreview = preview,
        )
        val out = NoteCodec.fromServer(message)
        assertEquals(reply, out.replyTo)
        assertEquals(preview, out.linkPreview)
        assertEquals(media, out.mediaObjectId)
        assertEquals(10, out.imageWidth)
        assertEquals(20, out.imageHeight)
        assertTrue(out.hasFullMedia)
        assertEquals(99L, out.mediaByteCount)
        assertEquals("a.pdf", out.fileName)
        assertEquals(3, out.pageCount)
        assertEquals(4_200, out.durationMs)
        assertEquals(waveform, out.voiceWaveform)
        assertEquals("hello", out.transcript)
    }

    // ---- The "n" extension point ----

    @Test
    fun withNoteDataAttachesN() {
        val message = ChatMessage(UUID.randomUUID(), NotesIdentity.STORE_KEY, UUID.randomUUID(), "hi", Instant.ofEpochSecond(1), isMine = true)
        val noted = NoteCodec.withNoteData(message, """{"t":"text","c":"hi","n":{"x":1}}""".toByteArray())
        assertEquals(buildJsonObject { put("x", 1) }, noted.note)
        assertEquals(message, NoteCodec.withNoteData(message, """{"t":"text","c":"hi"}""".toByteArray()))
        assertEquals(message, NoteCodec.withNoteData(message, "plain".toByteArray()))
        // fromServer keeps what the decode hook attached.
        assertEquals(noted.note, NoteCodec.fromServer(noted).note)
    }

    @Test
    fun v1SendsNoNoteData() {
        assertNull(NoteCodec.envelopeExtras())
        assertNull(NoteCodec.envelopeExtras(buildJsonObject { }))
        val wire = NoteCodec.textWire("hi", null, null)
        assertEquals(MessageTextPayload.textWire("hi", null, null), wire)
        assertFalse(wire.wire.contains("\"n\""))
    }

    @Test
    fun noteDataIsSealedUnderNAndReadersWithoutTheHookShowTheBody() {
        val wire = NoteCodec.textWire("hi", null, null, buildJsonObject { put("x", 1) }).wire
        assertEquals("""{"c":"hi","n":{"x":1},"t":"text"}""", wire)
        // A reader without the hook (any build's text parser) still shows the body.
        assertEquals("hi", MessageTextPayload.parse(wire).body)
        // Binding the recipient for the send keeps the note data.
        assertTrue(MessageTextPayload.bound(wire, UUID.randomUUID()).contains(""""n":{"x":1}"""))
    }
}
