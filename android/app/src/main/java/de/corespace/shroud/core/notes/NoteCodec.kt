package de.corespace.shroud.core.notes

import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.model.ReceiptStatus
import de.corespace.shroud.core.net.wire.LenientJson
import de.corespace.shroud.core.net.wire.LinkPreview
import de.corespace.shroud.core.net.wire.MessageReplyReference
import de.corespace.shroud.core.net.wire.MessageTextPayload
import de.corespace.shroud.core.net.wire.WireText
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * Reads and shapes a note as it comes from the server's self conversation.
 *
 * Human: Older builds sent to-dos as text starting with `[todo:0]` / `[todo:1]`; they now show as
 * plain text with that marker removed. Nothing on the server is rewritten.
 * Agent: Note-only plaintext data lives under the optional `"n"` object of the text and media
 * envelopes; only this object reads it (`MessageTextPayload.parse` ignores it).
 */
object NoteCodec {
    private const val LEGACY_TODO_OPEN = "[todo:0]"
    private const val LEGACY_TODO_DONE = "[todo:1]"

    /** Removes the 8-character `[todo:0]` / `[todo:1]` marker older to-do notes start with. */
    fun stripLegacyTodo(text: String): String =
        if (text.startsWith(LEGACY_TODO_OPEN) || text.startsWith(LEGACY_TODO_DONE)) text.substring(LEGACY_TODO_OPEN.length) else text

    /** The note-only `n` object inside a text or media envelope, or null when there is none. */
    fun noteData(plaintext: String): JsonObject? {
        val trimmed = WireText.trimWhitespacesAndNewlines(plaintext)
        if (!trimmed.startsWith("{") || !trimmed.endsWith("}")) return null
        return LenientJson.parseObject(trimmed)?.get("n") as? JsonObject
    }

    /**
     * Decode hook: the note-only data of a self-conversation message's opened plaintext, attached as
     * [ChatMessage.note]. A plaintext without `"n"` leaves the message as it is.
     *
     * Agent: Called once, from `MessageDecoder.decodeChecked` for the Notes chat (chat peer = me).
     */
    fun withNoteData(message: ChatMessage, plaintext: ByteArray): ChatMessage {
        val text = LenientJson.utf8OrNull(plaintext) ?: return message
        val n = noteData(text) ?: return message
        return message.copy(note = n)
    }

    /**
     * Encode hook: the keys a note's envelope carries beyond the ordinary text shape. v1 sends no note
     * data, so it returns null and the wire is unchanged; a feature that stores note data passes it
     * here and it is sealed as `"n"`.
     */
    fun envelopeExtras(note: JsonObject? = null): JsonObject? =
        if (note == null || note.isEmpty()) null else JsonObject(mapOf("n" to note))

    /**
     * The plaintext of a text note: the ordinary text wire (quote, preview) plus [envelopeExtras]. The
     * recipient (`to`) is bound later by the send, like any text.
     *
     * Agent: The single Notes text send ([NotesSync.sendText]) seals this.
     */
    fun textWire(
        body: String,
        replyTo: MessageReplyReference?,
        linkPreview: LinkPreview?,
        note: JsonObject? = null,
    ): MessageTextPayload.TextWire {
        val plain = MessageTextPayload.textWire(body, replyTo, linkPreview)
        val extras = envelopeExtras(note) ?: return plain
        return plain.copy(wire = adding(extras, plain.wire, body))
    }

    /** [wire] as a text envelope with [extras] added; the envelope's own keys always win. */
    private fun adding(extras: JsonObject, wire: String, body: String): String {
        val trimmed = WireText.trimWhitespacesAndNewlines(wire)
        val parsed = if (trimmed.startsWith("{") && trimmed.endsWith("}")) LenientJson.parseObject(trimmed) else null
        val fields = LinkedHashMap<String, JsonElement>()
        if (parsed != null && LenientJson.string(parsed["t"]) == MessageTextPayload.KIND) {
            fields.putAll(parsed)
        } else {
            fields["c"] = JsonPrimitive(body)
            fields["t"] = JsonPrimitive(MessageTextPayload.KIND)
        }
        for ((key, value) in extras) fields.putIfAbsent(key, value)
        return LenientJson.encode(LenientJson.sortedKeys(JsonObject(fields)))
    }

    /**
     * A message read from the server's self conversation, ready for the Notes thread.
     *
     * Human: Re-keys it under the Notes sentinel, marks it mine and sent, and shows legacy to-do
     * text as plain text.
     * Agent: Every payload field is kept; transient local state (`sendError`, `pendingSync`,
     * `reactions`) is not copied.
     */
    fun fromServer(message: ChatMessage): ChatMessage = message.copy(
        peerUserId = NotesIdentity.STORE_KEY,
        text = if (message.kind == ChatMessageKind.Text) stripLegacyTodo(message.text) else message.text,
        isMine = true,
        receipt = ReceiptStatus.Sent,
        sendError = null,
        pendingSync = false,
        reactions = emptyList(),
    )
}
