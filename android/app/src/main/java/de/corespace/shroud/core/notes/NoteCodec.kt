package de.corespace.shroud.core.notes

import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.model.ReceiptStatus
import de.corespace.shroud.core.net.wire.LenientJson
import de.corespace.shroud.core.net.wire.WireText
import kotlinx.serialization.json.JsonObject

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
     * A message read from the server's self conversation, ready for the Notes thread.
     *
     * Human: Re-keys it under the Notes sentinel, marks it mine and sent, and shows legacy to-do
     * text as plain text.
     * Agent: Every payload field is kept; transient local state (`sendError`, `todoDone`,
     * `pendingSync`, `reactions`) is not copied.
     */
    fun fromServer(message: ChatMessage): ChatMessage = message.copy(
        peerUserId = NotesIdentity.STORE_KEY,
        text = if (message.kind == ChatMessageKind.Text) stripLegacyTodo(message.text) else message.text,
        isMine = true,
        receipt = ReceiptStatus.Sent,
        sendError = null,
        todoDone = null,
        pendingSync = false,
        reactions = emptyList(),
    )
}
