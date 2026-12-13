package de.corespace.shroud.core.messaging

import de.corespace.shroud.core.crypto.B64
import de.corespace.shroud.core.crypto.CryptoError
import de.corespace.shroud.core.crypto.MessageCrypto
import de.corespace.shroud.core.crypto.OpenAs
import de.corespace.shroud.core.crypto.PeerLocks
import de.corespace.shroud.core.media.files.AudioTags
import de.corespace.shroud.core.media.files.FileNames
import de.corespace.shroud.core.model.Bytes
import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.model.ReceiptStatus
import de.corespace.shroud.core.model.hasLargeLinkImage
import de.corespace.shroud.core.net.ContentType
import de.corespace.shroud.core.net.ConversationItemDto
import de.corespace.shroud.core.net.MessageDto
import de.corespace.shroud.core.net.wire.LenientJson
import de.corespace.shroud.core.net.wire.LinkPreview
import de.corespace.shroud.core.net.wire.MediaMessagePayload
import de.corespace.shroud.core.net.wire.MessageReplyReference
import de.corespace.shroud.core.net.wire.MessageTextPayload
import de.corespace.shroud.core.net.wire.SealedRecipient
import de.corespace.shroud.core.net.wire.VoiceTake
import de.corespace.shroud.core.net.wire.WireText
import de.corespace.shroud.core.notes.NoteCodec
import de.corespace.shroud.core.notes.NotesIdentity
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.withContext

/**
 * Our identity keys, for opening envelopes (`IdentityKeyMaterial` behind `CryptoController.withMaterial`).
 * Never let the arrays escape [withKeys]'s block.
 */
interface OwnKeys {
    val isUnlocked: Boolean

    /** Runs [block] with our agreement private key and identity public key; null while chats are locked. */
    fun <T> withKeys(block: (ourPrivate: ByteArray, ourPublic: ByteArray) -> T): T?
}

/** `MessageCrypto.open` (W1-CRYPTO), behind an interface so tests can count opens. Blocking CPU work. */
fun interface EnvelopeOpener {
    fun open(
        envelope: ByteArray,
        peerUserId: UUID,
        ourPrivate: ByteArray,
        ourPublic: ByteArray,
        senderPublic: ByteArray,
        role: OpenAs,
    ): ByteArray
}

/**
 * Decrypts a server [MessageDto] into a bubble (`MessageDecoder.swift`; messaging-core §9).
 *
 * The Double Ratchet is one-shot: the first open as recipient spends the message key, so every later
 * decode of the same id must come from the sealed plaintext cache. The pipeline therefore looks for
 * a held readable copy and the cache before it opens, and saves the plaintext right after a
 * successful open. iOS gets that sequence atomically from `@MainActor`; here it runs under the
 * peer's [PeerLocks] lock with the cache re-checked once the lock is held (messaging-core §23 item 2,
 * D4), so an `ingest` and a page decode of the same message open it once. Fetching the sender's key
 * (network on first use) stays outside the lock.
 *
 * Media is read from the local caches only — never downloaded here (`MessageDecoder.swift:296-300`):
 * [hasMedia] says whether the decrypted bytes are on this device ([ChatMessage.hasFullMedia]).
 *
 * @param store the sealed plaintext cache; its reads and writes are blocking and run on [io].
 * @param compute where [opener] runs (CPU).
 */
class MessageDecoder(
    private val store: MessagingStore,
    private val keys: OwnKeys,
    private val opener: EnvelopeOpener,
    private val peerLocks: PeerLocks,
    private val hasMedia: (UUID) -> Boolean,
    private val io: CoroutineDispatcher,
    private val compute: CoroutineDispatcher,
) {
    /**
     * What a decode reads besides the DTO (`MessageDecoder.Context`, `MessageDecoder.swift:9-18`):
     * snapshots of the chat list and threads taken on the main thread, and the sender's pinned key
     * (`PeerIdentities.resolvePublicKey`; our own key when the sender is us, `MessagingController.swift:4466-4469`).
     */
    class Context(
        val me: UUID,
        val conversations: List<ConversationItemDto>,
        val threads: Map<UUID, List<ChatMessage>>,
        val resolveSenderKey: suspend (UUID) -> ByteArray,
    )

    /**
     * The bubble for [dto] (`decodeMessage`, `MessagingController.swift:4447-4506`). [forcePeer] keys
     * it under that thread whatever the decode guessed: a page decode always knows its thread
     * (messaging-core §8.2 Android improvement; iOS forces only for Notes).
     *
     * [chatPeer] is the peer of the chat the server listed [dto] in (our own id for Notes). A message
     * that is neither ours nor theirs is shown as unreadable: it is not opened, nothing is read from
     * the caches for it, and its sender's key is never fetched or pinned. Otherwise the server could
     * have account X seal a message and list it in the chat with Bob, where it would show as Bob's
     * (security audit M7).
     *
     * A plaintext that names its recipient ([SealedRecipient]) must name that chat's peer when it is
     * ours (our own id in Notes) and us when it is theirs; otherwise it is our message to someone else
     * re-filed under this chat (the `self` box does not say whom it was for) and shows the same way,
     * opened but neither shown nor cached. Without [chatPeer] our own message is checked against the
     * conversation's peer; when that is unknown too, only a media payload or annotation labelled
     * `text` is refused ([SealedRecipient.relabelled]). One that names nobody (older builds) shows
     * as before.
     */
    suspend fun decode(dto: MessageDto, context: Context, forcePeer: UUID? = null, chatPeer: UUID? = null): ChatMessage =
        decodeChecked(dto, context, forcePeer, chatPeer).message

    /**
     * A decoded bubble, and whether it was refused: from outside the chat or misaddressed. Neither is
     * delivered here. [unopened]: nothing readable was found for it (no ciphertext, or the envelope
     * did not open and nothing was cached or held), so the bubble is a stand-in and whom it was for
     * is unknown (iOS `Outcome.unopened`; `NotesIngest` needs it).
     */
    class Decoded(val message: ChatMessage, val refused: Boolean, val unopened: Boolean = false)

    /** [decode], saying whether the message was refused (no delivery ack for it, security audit M7). */
    suspend fun decodeChecked(dto: MessageDto, context: Context, forcePeer: UUID? = null, chatPeer: UUID? = null): Decoded {
        val decoded = if (chatPeer != null && dto.senderUserId != context.me && dto.senderUserId != chatPeer) {
            Decoded(outsider(dto, forcePeer ?: chatPeer), refused = true)
        } else {
            decodeAsIs(dto, context, chatPeer)
        }
        var message = decoded.message
        // Notes (chat peer = me): the codec reads the note-only data of what opened, once, here.
        if (chatPeer != null && chatPeer == context.me && !decoded.refused && !decoded.unopened && !message.deleted) {
            withContext(io) { store.plaintext(dto.id, dto.senderUserId) }?.let { message = NoteCodec.withNoteData(message, it) }
        }
        return if (forcePeer != null && message.peerUserId != forcePeer) {
            Decoded(message.copy(peerUserId = forcePeer), decoded.refused, decoded.unopened)
        } else if (message !== decoded.message) {
            Decoded(message, decoded.refused, decoded.unopened)
        } else {
            decoded
        }
    }

    /** A text bubble saying it cannot be read, with no media to fetch: the existing failed-decrypt state. */
    private fun outsider(dto: MessageDto, peer: UUID): ChatMessage =
        Base(dto, peer, isMine = false, receipt = ReceiptStatus.Sent).message(text = ThreadMessageMerge.UNABLE_TO_DECRYPT)

    /** The plaintext names someone else than this chat's recipient; thrown by [open] before it caches. */
    private class Misaddressed : Exception()

    /** `MessageDecoder.decode`, `MessageDecoder.swift:30-294`. */
    private suspend fun decodeAsIs(dto: MessageDto, context: Context, chatPeer: UUID?): Decoded {
        val me = context.me
        val isMine = dto.senderUserId == me
        // `:36-39`: our own message belongs to the conversation's peer.
        val conversationPeer = if (isMine) context.conversations.firstOrNull { it.id == dto.conversationId }?.peer?.id else null
        val peer = if (isMine) conversationPeer ?: dto.senderUserId else dto.senderUserId
        val receipt = if (isMine) receiptStatus(dto) else ReceiptStatus.Sent
        val isMedia = dto.contentType == ContentType.MEDIA
        val base = Base(dto, peer, isMine, receipt)
        // Whom the plaintext must name, if it names anyone (security audit M7): the chat's peer for
        // ours (us in Notes), us for theirs. Null: the chat of our own message is not known, so `to`
        // cannot be checked, but a payload relabelled `text` is misfiled in any chat (security audit C1).
        val recipient: UUID? = if (isMine) chatPeer ?: conversationPeer else me
        val misfiled = { plain: ByteArray ->
            if (recipient != null) {
                !SealedRecipient.accepts(plain, dto.contentType, recipient)
            } else {
                SealedRecipient.relabelled(plain, dto.contentType)
            }
        }
        // Like a message from outside the chat: unreadable, no media, nothing of its body kept.
        val refused = { Decoded(base.message(text = ThreadMessageMerge.UNABLE_TO_DECRYPT), refused = true) }

        if (dto.deletedForEveryone) {
            // `:44-58`.
            return Decoded(
                base.message(
                    text = ThreadMessageMerge.MESSAGE_DELETED,
                    deleted = true,
                    kind = if (isMedia) ChatMessageKind.Image else ChatMessageKind.Text,
                    mediaObjectId = dto.mediaObjectId,
                ),
                refused = false,
            )
        }

        // A held copy skips the envelope and with it the sender check (invariant 12). Message ids
        // are chosen by the server, so a copy is reused only for the same sender — and for a peer's
        // message, from that peer's chat; for ours, from the chat of [recipient] (security audit M7):
        // another chat's message re-served under this id is opened for real, and checked. iOS
        // reuses by id alone (`MessageDecoder.swift:60-61`); review W2.
        val existing = (
            context.threads[peer]?.firstOrNull { it.id == dto.id }
                ?: context.threads.values.asSequence().flatten().firstOrNull { it.id == dto.id }
            )?.takeIf {
                it.senderUserId == dto.senderUserId &&
                    (if (isMine) ownCopyInChat(it.peerUserId, recipient, me) else it.peerUserId == dto.senderUserId)
            }
        if (existing != null && !existing.deleted && !ThreadMessageMerge.isFailedDecryptText(existing.text)) {
            return Decoded(fromHeld(existing, base, isMedia, recipient), refused = false)
        }

        // `:138-166`: an earlier open left the plaintext in the cache — maybe in another chat.
        cachedPlaintext(dto.id, dto.senderUserId, isMedia)?.let { cached ->
            if (misfiled(cached)) return refused()
            return Decoded(if (isMedia) decodeMedia(base, cached) else textMessage(base, cached), refused = false)
        }

        // `:168-184`. Nothing to open and nothing held: whom it was for is unknown.
        val envelope = dto.ciphertext?.let(MessageCrypto::fromWire)
            ?: return Decoded(
                base.message(
                    text = if (isMedia) ChatListFormatting.PHOTO else ThreadMessageMerge.UNABLE_TO_DECRYPT,
                    kind = if (isMedia) ChatMessageKind.Image else ChatMessageKind.Text,
                    mediaObjectId = dto.mediaObjectId,
                ),
                refused = false,
                unopened = true,
            )

        return try {
            val plain = open(dto, envelope, peer, isMine, me, context, misfiled)
            Decoded(if (isMedia) decodeMedia(base, plain) else textMessage(base, plain), refused = false)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Misaddressed) {
            refused()
        } catch (_: Exception) {
            // `:246-293`: whatever this device still has, else the placeholder.
            val cached = withContext(io) { store.plaintext(dto.id, dto.senderUserId) }
            if (cached != null && misfiled(cached)) return refused()
            if (!isMedia && cached != null) {
                LenientJson.utf8OrNull(cached)?.let { return Decoded(textMessage(base, MessageTextPayload.parse(it)), refused = false) }
            }
            if (isMedia && cached != null) return Decoded(decodeMedia(base, cached), refused = false)
            if (existing != null && !existing.deleted && !ThreadMessageMerge.isFailedDecryptText(existing.text)) {
                return Decoded(existing, refused = false)
            }
            // Did not open, nothing cached or held: whom it was for is unknown.
            Decoded(
                base.message(
                    text = if (isMedia) ThreadMessageMerge.MEDIA_PLACEHOLDER else ThreadMessageMerge.UNABLE_TO_DECRYPT,
                    kind = if (isMedia) ChatMessageKind.Image else ChatMessageKind.Text,
                    mediaObjectId = dto.mediaObjectId,
                    hasFullMedia = hasMedia(dto.id),
                ),
                refused = false,
                unopened = true,
            )
        }
    }

    /**
     * Whether our own copy held under thread [threadKey] is in the chat of [recipient]: that peer's
     * thread, or Notes for us. Any thread when the chat is not known ([recipient] null).
     */
    private fun ownCopyInChat(threadKey: UUID, recipient: UUID?, me: UUID): Boolean =
        recipient == null || threadKey == recipient || (recipient == me && threadKey == NotesIdentity.STORE_KEY)

    /**
     * The thread already shows a readable copy (`MessageDecoder.swift:60-136`): keep it, raise our
     * receipt, re-cache a text body the cache lost, read back an envelope an old build stored as text,
     * note media that is on the device by now, and repair a media note an iOS bug stamped as a photo.
     * [recipient] is the chat's recipient the copy was checked for (null: not known).
     */
    private suspend fun fromHeld(existing: ChatMessage, base: Base, isMedia: Boolean, recipient: UUID?): ChatMessage {
        val dto = base.dto
        var merged = existing
        if (base.isMine) {
            val serverReceipt = receiptStatus(dto)
            if (serverReceipt.rank > existing.receipt.rank) merged = merged.copy(receipt = serverReceipt)
        }
        if (!isMedia) {
            withContext(io) {
                // `:75-86`: re-seal what the bubble carries, quote included, and the recipient its
                // chat stands for, so a later decode from the cache is checked like the envelope.
                if (store.plaintext(dto.id, dto.senderUserId) == null) {
                    store.savePlaintext(
                        dto.id,
                        dto.senderUserId,
                        MessageTextPayload.wire(existing.text, existing.replyTo, existing.linkPreview, recipient).toByteArray(Charsets.UTF_8),
                    )
                }
            }
            // `:87-96`: a build without reply support stored the raw envelope as the text.
            if (merged.replyTo == null && merged.linkPreview == null) {
                val parsed = MessageTextPayload.parse(existing.text)
                if (parsed.replyTo != null || parsed.linkPreview != null) {
                    merged = merged.copy(text = parsed.body, replyTo = parsed.replyTo, linkPreview = parsed.linkPreview)
                }
            }
        }
        // `:97-116`: the bytes reached the media cache meanwhile.
        val holdsMedia = existing.kind == ChatMessageKind.Image || existing.kind == ChatMessageKind.Voice ||
            existing.kind == ChatMessageKind.Video || existing.kind == ChatMessageKind.File || existing.hasLargeLinkImage
        if (!merged.hasFullMedia && holdsMedia && hasMedia(dto.id)) merged = merged.copy(hasFullMedia = true)
        // `:117-133`: iOS 26/27's JSONDecoder failed the payload and stamped every media note a photo.
        if (isMedia && existing.kind == ChatMessageKind.Image) {
            val plain = withContext(io) { store.plaintext(dto.id, dto.senderUserId) }
            val payload = plain?.let(MediaMessagePayload::parse)
            val addressed = plain != null && (recipient == null || SealedRecipient.accepts(plain, dto.contentType, recipient))
            if (plain != null && payload != null && addressed && (payload.isFile || payload.isVoice || payload.isVideo || payload.isLink)) {
                return decodeMedia(base, plain)
            }
        }
        return merged
    }

    /**
     * Opens [envelope] once (`MessageDecoder.swift:186-216`) and caches the plaintext. Our own
     * messages and notes to self open as [OpenAs.Sender] from our self box and never advance a
     * peer's ratchet; a peer's message opens as [OpenAs.Recipient] with their pinned key. A plaintext
     * [misfiled] says is for someone else throws [Misaddressed] and is not cached.
     */
    private suspend fun open(
        dto: MessageDto,
        envelope: ByteArray,
        peer: UUID,
        isMine: Boolean,
        me: UUID,
        context: Context,
        misfiled: (ByteArray) -> Boolean,
    ): ByteArray {
        val isSelfNote = isMine && peer == me
        // Network on first use (TOFU pin), so outside the lock (messaging-core §23 item 2).
        val senderKey = if (isMine) null else context.resolveSenderKey(dto.senderUserId)
        val lockPeer = if (isSelfNote) me else peer
        return peerLocks.withPeer(lockPeer) {
            // A concurrent decode of the same message may have opened it while we waited.
            withContext(io) { store.plaintext(dto.id, dto.senderUserId) }
                ?.takeIf { dto.contentType != ContentType.MEDIA || MediaMessagePayload.parse(it) != null }
                ?.let {
                    if (misfiled(it)) throw Misaddressed()
                    return@withPeer it
                }
            val plain = withContext(compute) {
                keys.withKeys { ourPrivate, ourPublic ->
                    if (isMine) {
                        opener.open(envelope, if (isSelfNote) me else peer, ourPrivate, ourPublic, ourPublic, OpenAs.Sender)
                    } else {
                        opener.open(envelope, dto.senderUserId, ourPrivate, ourPublic, senderKey!!, OpenAs.Recipient)
                    }
                } ?: throw CryptoError.Locked
            }
            // Checked before it is cached (security audit M7).
            if (misfiled(plain)) throw Misaddressed()
            withContext(io) { store.savePlaintext(dto.id, dto.senderUserId, plain) }
            plain
        }
    }

    /**
     * The cached plaintext when it fits the content type (`MessageDecoder.swift:138-140`) and was
     * saved for this [sender] (the cache is bound to it, so a re-served id finds nothing).
     */
    private suspend fun cachedPlaintext(id: UUID, sender: UUID, isMedia: Boolean): ByteArray? {
        val cached = withContext(io) { store.plaintext(id, sender) } ?: return null
        return if (!isMedia || MediaMessagePayload.parse(cached) != null) cached else null
    }

    /** A text bubble from its plaintext: a reply/preview envelope, or the raw text (`MessageDecoder.swift:151-165, 229-245`). */
    private fun textMessage(base: Base, plain: ByteArray): ChatMessage =
        textMessage(base, MessageTextPayload.parse(LenientJson.utf8OrNull(plain) ?: ThreadMessageMerge.BINARY_MESSAGE))

    private fun textMessage(base: Base, parsed: MessageTextPayload.Parsed): ChatMessage =
        base.message(text = parsed.body, replyTo = parsed.replyTo, linkPreview = parsed.linkPreview)

    /**
     * A media bubble from its payload and the local cache only (`decodeMedia`,
     * `MessageDecoder.swift:301-434`): a file, a large link image (a text bubble), a voice note, a
     * video, or a photo; "Media" when neither a payload nor bytes exist. A video shows its poster
     * only once the video itself is on the device (`:382-383`).
     */
    private fun decodeMedia(base: Base, plain: ByteArray): ChatMessage {
        val dto = base.dto
        val cached = hasMedia(dto.id)
        val payload = MediaMessagePayload.parse(plain)
        val preview = payload?.previewJpeg?.let(Bytes::adopt)

        if (payload != null && payload.isFile) {
            // Before the MIME sniffing below (docs/file-sharing.md §1): a PDF or an `image/*` file
            // is a file. The name is cleaned again here; its type comes from that name, never `mime`.
            return base.message(
                text = payload.c?.let(WireText::trimWhitespacesAndNewlines).orEmpty(),
                kind = ChatMessageKind.File,
                mediaObjectId = dto.mediaObjectId,
                imageWidth = payload.w.takeIf { it > 0 },
                imageHeight = payload.h.takeIf { it > 0 },
                hasFullMedia = cached,
                previewJpeg = preview,
                mediaByteCount = payload.s,
                replyTo = payload.re,
                fileName = FileNames.clean(payload.n.orEmpty()),
                pageCount = payload.pg,
                // An audio file's length and tags (§11.2), the tags cleaned again here.
                durationMs = payload.d?.takeIf { it >= 1 },
                audioTitle = AudioTags.clean(payload.ti),
                audioArtist = AudioTags.clean(payload.ar),
            )
        }
        if (payload != null && payload.isLink) {
            // `:314-337`.
            return base.message(
                text = payload.c ?: "",
                kind = ChatMessageKind.Text,
                mediaObjectId = dto.mediaObjectId,
                imageWidth = payload.w.takeIf { it > 0 },
                imageHeight = payload.h.takeIf { it > 0 },
                hasFullMedia = cached,
                previewJpeg = preview,
                mediaByteCount = payload.s,
                replyTo = payload.re,
                linkPreview = payload.lp,
            )
        }
        if (payload != null && payload.isVoice) {
            // `:339-360`.
            val transcript = payload.c?.let(WireText::trimWhitespacesAndNewlines)
            return base.message(
                text = transcript?.takeIf { it.isNotEmpty() } ?: ChatListFormatting.VOICE_MESSAGE,
                kind = ChatMessageKind.Voice,
                mediaObjectId = dto.mediaObjectId,
                hasFullMedia = cached,
                durationMs = payload.d,
                voiceWaveform = waveform(payload.wf),
                // The note's place in a take longer than one note (docs/voice-takes.md): playback finds the next by it.
                voiceTake = payload.take,
                transcript = transcript,
                replyTo = payload.re,
            )
        }
        if (payload != null && payload.isVideo) {
            // `:362-390`.
            val caption = payload.c?.let(WireText::trimWhitespacesAndNewlines) ?: ""
            return base.message(
                text = caption.ifEmpty { ChatListFormatting.VIDEO },
                kind = ChatMessageKind.Video,
                mediaObjectId = dto.mediaObjectId,
                imageWidth = payload.w,
                imageHeight = payload.h,
                posterJpeg = if (cached) preview else null,
                previewJpeg = preview,
                mediaByteCount = payload.s,
                hasFullMedia = cached,
                durationMs = payload.d,
                replyTo = payload.re,
            )
        }
        if (!cached && payload == null) {
            // `:398-412`.
            return base.message(text = ThreadMessageMerge.MEDIA_PLACEHOLDER, kind = ChatMessageKind.Image, mediaObjectId = dto.mediaObjectId)
        }
        // `:392-433`.
        val caption = payload?.c?.let(WireText::trimWhitespacesAndNewlines) ?: ""
        return base.message(
            text = caption.ifEmpty { ChatListFormatting.PHOTO },
            kind = ChatMessageKind.Image,
            mediaObjectId = dto.mediaObjectId,
            imageWidth = payload?.w,
            imageHeight = payload?.h,
            hasFullMedia = cached,
            previewJpeg = preview,
            mediaByteCount = payload?.s,
            replyTo = payload?.re,
        )
    }

    /** The fields every bubble of one DTO shares. */
    private class Base(val dto: MessageDto, val peer: UUID, val isMine: Boolean, val receipt: ReceiptStatus) {
        fun message(
            text: String,
            deleted: Boolean = false,
            kind: ChatMessageKind = ChatMessageKind.Text,
            mediaObjectId: UUID? = null,
            imageWidth: Int? = null,
            imageHeight: Int? = null,
            hasFullMedia: Boolean = false,
            posterJpeg: Bytes? = null,
            previewJpeg: Bytes? = null,
            mediaByteCount: Long? = null,
            durationMs: Int? = null,
            voiceWaveform: Bytes? = null,
            voiceTake: VoiceTake? = null,
            transcript: String? = null,
            replyTo: MessageReplyReference? = null,
            linkPreview: LinkPreview? = null,
            fileName: String? = null,
            pageCount: Int? = null,
            audioTitle: String? = null,
            audioArtist: String? = null,
        ) = ChatMessage(
            id = dto.id,
            peerUserId = peer,
            senderUserId = dto.senderUserId,
            text = text,
            createdAt = dto.createdAt,
            createdAtWire = dto.createdAtWire,
            isMine = isMine,
            deleted = deleted,
            receipt = receipt,
            kind = kind,
            mediaObjectId = mediaObjectId,
            imageWidth = imageWidth,
            imageHeight = imageHeight,
            hasFullMedia = hasFullMedia,
            posterJpeg = posterJpeg,
            previewJpeg = previewJpeg,
            mediaByteCount = mediaByteCount,
            durationMs = durationMs,
            voiceWaveform = voiceWaveform,
            voiceTake = voiceTake,
            transcript = transcript,
            replyTo = replyTo,
            linkPreview = linkPreview,
            fileName = fileName,
            pageCount = pageCount,
            audioTitle = audioTitle,
            audioArtist = audioArtist,
        )
    }

    companion object {
        /** `read` → read, else `delivered` → delivered, else sent (`MessageDecoder.swift:20-24`). Our own messages only. */
        fun receiptStatus(dto: MessageDto): ReceiptStatus = when {
            dto.read == true -> ReceiptStatus.Read
            dto.delivered == true -> ReceiptStatus.Delivered
            else -> ReceiptStatus.Sent
        }

        /** `VoiceWaveform.decode` (`ShroudUI/Components/VoiceWaveformView.swift:76-79`): strict Base64, empty → none. */
        private fun waveform(base64: String?): Bytes? =
            base64?.let(B64::decodeStrict)?.takeIf { it.isNotEmpty() }?.let(Bytes::adopt)
    }
}
