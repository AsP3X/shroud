import CryptoKit
import Foundation
import os
import Security
import UIKit

// Note: local chat history, media, and plaintext caches are AES-256-GCM sealed with
// `IdentityKeyMaterial.historyKey` (BIP39-derived, never uploaded). See LocalHistoryCrypto.

/// Live contacts + chats state; seals plaintext with MessageCrypto before send.
///
/// Offline: hydrated from `LocalMessageStore` (90 days of peer chats + full Notes history).
/// Network merges replace the cache when online; outbound text queues until connectivity returns.
@MainActor
@Observable
final class MessagingController {
    /// Local-only "Notes to me" peer — never used as an API peer_user_id.
    nonisolated static let notesPeerID = NotesIdentity.storeKey
    static let notesDisplayName = NotesPresentation.title

    private(set) var contacts: [ContactItemDTO] = []
    private(set) var incomingRequests: [ContactRequestDTO] = []
    private(set) var conversations: [ConversationItemDTO] = []
    private(set) var isLoadingContacts = false
    private(set) var isLoadingChats = false
    /// Flips once per sign-in, when the first load *settles* (success or failure). Drives the
    /// skeleton so a background poll can never swap loaded rows back out for placeholders,
    /// and so a failing server shows the empty state instead of shimmering forever.
    private(set) var hasLoadedContacts = false
    private(set) var hasLoadedChats = false
    /// A list from the server arrived this session (`hasLoadedChats` is also set by the disk cache).
    private(set) var hasLoadedServerChats = false
    /// Why the last list load failed, per list — nil once one succeeds. Separate from
    /// `lastError` (which any action can overwrite) because the lists render these directly:
    /// an unreachable server has to say so instead of claiming the account is empty.
    private(set) var contactsError: String?
    private(set) var chatsError: String?
    private(set) var lastError: String?
    /// No usable network path, or the server does not answer (lists still show local cache).
    /// Follows `offlineStatus`; never set directly.
    private(set) var isOffline: Bool = false

    /// Decrypted messages by peer user id (newest last). Notes use `notesPeerID`.
    private(set) var threads: [UUID: [ChatMessage]] = [:]
    /// Peers typing to us right now; each lapses after `typingExpiry` unless refreshed.
    private(set) var typingPeerIDs: Set<UUID> = []
    private var typingExpiryTasks: [UUID: Task<Void, Never>] = [:]
    /// Outgoing typing: the peer we last told we were typing, when, and the idle timer that
    /// says we stopped.
    private var typingSentTo: UUID?
    private var typingSentAt: Date?
    private var typingIdleTask: Task<Void, Never>?
    /// Peers recording a voice note to us right now; same expiry as typing.
    private(set) var recordingPeerIDs: Set<UUID> = []
    private var recordingExpiryTasks: [UUID: Task<Void, Never>] = [:]
    /// Outgoing recording: the peer we last told we were recording, and the keepalive.
    private var recordingSentTo: UUID?
    private var recordingSentAt: Date?
    private var recordingKeepaliveTask: Task<Void, Never>?
    private(set) var presenceByUser: [UUID: PresenceDTO] = [:]
    /// Unread inbound counts by peer: the server's (`unread_count`, the same on every device),
    /// raised by messages that arrive between two lists, cleared when the chat is read.
    private(set) var unreadCountByPeer: [UUID: Int] = [:]
    /// Peer whose conversation is currently on screen (suppresses unread increments).
    private(set) var activePeerID: UUID? {
        didSet { NotificationsController.shared.activePeerID = activePeerID }
    }
    /// Chats read here or on our other device, up to their `lastMessageAt` at the time. A list
    /// that raced the read still counts those messages; this keeps them read until something
    /// newer arrives.
    private var readThrough: [UUID: Date] = [:]
    /// Mutes being saved, by peer, so a racing list does not undo them meanwhile.
    private var pendingMutes: [UUID: ChatMuteDTO?] = [:]
    /// One read-marker request per chat at a time; a newer message queues another.
    private var chatReadTasks: [UUID: Task<Void, Never>] = [:]
    /// Chats read again while their request was out: one more request follows it.
    private var chatReadsQueued: Set<UUID> = []
    /// Reads the server did not get (offline, an error): sent again after the next list.
    private var chatReadRetries: Set<UUID> = []
    /// Whether the server keeps read markers (its list carries `unread_count`). An older one
    /// takes per-message receipts only.
    private var serverKeepsReadMarkers = true
    /// Which hold on a pending mute is current, so an earlier change's timer leaves a newer
    /// change's hold alone.
    private var pendingMuteHolds: [UUID: UUID] = [:]

    /// Server-side privacy flags as last confirmed by the server. Before the first load this
    /// is the server's defaults (no chat-delete consent, everything visible).
    private(set) var privacySettings = PrivacySettingsDTO(allowPeerChatDelete: false)
    /// Server-side consent: when true, a contact's "delete for both" also wipes this
    /// account's copy of the chat. Off until the account opts in — see `PrivacySettingsDTO`.
    var allowsPeerChatDelete: Bool { privacySettings.allowPeerChatDelete }
    /// False until the flags have been read from the server once (the toggles stay disabled).
    private(set) var hasLoadedPrivacySettings = false
    /// Users this account has blocked; drives the unblock list in Privacy & Security.
    private(set) var blockedUsers: [BlockItemDTO] = []
    /// Peers whose server identity key no longer matches the first-seen (TOFU) key.
    private(set) var identityChanges: [UUID: PeerIdentityChange] = [:]
    /// Contacts whose safety number was compared this session. The Keychain is the record;
    /// this set is what the contact screen observes when it changes.
    private(set) var verifiedPeers: Set<UUID> = []
    private var verifiedPeerIDs: Set<UUID> = []

    private let contactsService = ContactsService()
    private let messagesService = MessagesService()
    private let privacyService = PrivacyService()
    private let blocksService = BlocksService()
    private let notificationsService = NotificationsService()
    private let mediaService = MediaService()
    private let keyBundleService = KeyBundleService()
    private let peerKeys = PeerIdentityStore()
    /// Encrypted offline history + decrypt/media caches (not the network layer).
    private let local = MessagingLocalRepository()
    /// Notes sync state: history pages, sent notes and deletes (`NotesSync`). Session memory only.
    @ObservationIgnored private(set) lazy var notesSync = NotesSync(host: self, tracker: SelfConversationTracker())
    /// Routes live socket events into Notes before the peer-chat handlers see them.
    @ObservationIgnored private lazy var notesIngest = NotesIngest(tracker: notesSync.tracker, sync: notesSync)
    /// `prepareCachedState()` already loaded the sealed cache; the next `start()` skips it.
    private var hydratedAheadOfStart = false
    private let connectivity = ConnectivityMonitor()
    /// Why the app is offline, if it is. Publishes `isOffline`, and only a real change of it: the
    /// poll updates this every 3 s, and the same value again would still redraw its readers.
    @ObservationIgnored private var offlineStatus = OfflineStatus() {
        didSet {
            if isOffline != offlineStatus.isOffline { isOffline = offlineStatus.isOffline }
        }
    }
    private let realtime = RealtimeClient.shared
    /// True while the chats use the socket; a call may keep it open after that, and then only
    /// its `call.*` events matter (the call controller listens for those itself).
    private var realtimeActive = false
    /// Polling fallback when the WebSocket is down (common behind some reverse proxies).
    private var pollTask: Task<Void, Never>?
    /// Separate poll so contact invites still appear if WS is down.
    private var contactsPollTask: Task<Void, Never>?
    /// Coalesce overlapping refreshes — polling, WS events, and `.task` all fan into these.
    private var contactsRefreshTask: Task<Void, Never>?
    private var conversationsRefreshTask: Task<Void, Never>?
    /// One in-flight thread load per peer.
    private var threadLoadTasks: [UUID: Task<Void, Never>] = [:]
    /// Whether the in-flight load walks back through messages this device already holds.
    private var threadLoadReconciles: [UUID: Bool] = [:]
    /// One in-flight older-page load per peer, and the background walk that drives it.
    private var olderLoadTasks: [UUID: Task<Void, Never>] = [:]
    private var olderPrefetchTasks: [UUID: Task<Void, Never>] = [:]
    /// Peers whose history is all in `threads` (the server has nothing older to give).
    private(set) var olderHistoryExhausted: Set<UUID> = []
    /// Peers with an older page in flight (the chat shows a spinner at the top).
    private(set) var loadingOlderPeerIDs: Set<UUID> = []
    /// Dedup concurrent image/voice hydrate for the same message id.
    private var mediaHydrateTasks: [UUID: Task<Void, Never>] = [:]
    /// Serializes outbound flush so reconnect + poll don't double-send.
    private let outboundQueue = OutboundSendQueue()
    /// Presence is swept in bulk at most this often; live changes arrive over WS anyway.
    private var lastPresenceSweep: Date?
    private let presenceSweepInterval: TimeInterval = 30
    /// Optional call controller for WS call.* fan-in (bound from RootView).
    private weak var callController: CallController?

    private weak var sessionController: SessionController?
    private weak var cryptoController: CryptoController?
    /// Shared transcripts whose voice note is not in the thread yet (annotation arrived first),
    /// per chat (security audit W2).
    private var pendingSharedTranscripts = PendingSharedTranscripts()
    /// Own voice notes whose transcript is still being made, by optimistic id.
    private var voiceTranscriptsInFlight: Set<UUID> = []
    /// Server ids those notes were re-keyed to, so a late transcript finds its bubble.
    private var sentVoiceIDs: [UUID: UUID] = [:]
    /// Transcripts that landed while their note was still sending, by optimistic id;
    /// shared once the server has keyed the note.
    private var transcriptsAwaitingSend: [UUID: String] = [:]
    /// Our latest wanted reaction per message while a send for it is in flight: taps during
    /// the request collapse into one follow-up with the last choice.
    private var reactionIntents: [UUID: ReactionIntent] = [:]
    private var reactionSendTasks: [UUID: Task<Void, Never>] = [:]
    /// Our reaction as the server last confirmed it, per message with a send in flight.
    private var reactionRollback: [UUID: ReactionRollback] = [:]
    /// Catch-up cursors (store peer → highest reaction `seq` applied), read from disk once.
    private var reactionCursorCache: [UUID: Int64]?
    /// The last reaction of ours that could not be saved; the chip was put back. The chat shows
    /// it as a toast.
    private(set) var reactionFailure: ReactionFailure?
    /// Most emoji one person may leave on one message: the server's setting (`GET /config`),
    /// remembered for offline starts. 5 until the server has said.
    private(set) var reactionLimit: Int = UserDefaults.standard.object(forKey: MessagingController.reactionLimitKey) as? Int ?? 5
    nonisolated static let reactionLimitKey = "shroud.reactions.maxPerUser"
    /// Saves of threads whose reactions changed, batched: a burst of events writes once.
    private var reactionPersistTasks: [UUID: Task<Void, Never>] = [:]
    /// Highest reaction seq this device marked seen per chat. A conversations refresh that
    /// raced the seen call still carries the old badge; this keeps it from coming back.
    private var reactionsSeenLocally: [UUID: Int64] = [:]
    private var conversationsRefreshSoon: Task<Void, Never>?
    /// Per chat, bumped when a reaction changes (a tap, the other side, our other device) and
    /// not when history loads: the thread animates on it (`reactionRevision(for:)`).
    private var reactionRevisions: [UUID: Int] = [:]
    /// Chats with a catch-up running → the lowest snapshot of a history page published
    /// meanwhile: the cursor must not pass it (see `catchUpReactions`).
    private var reactionCatchUpFloors: [UUID: Int64] = [:]

    /// Expose realtime health for diagnostics UI if needed.
    var isRealtimeConnected: Bool { realtime.isConnected }

    enum ChatMessageKind: Equatable, Sendable {
        case text
        case image
        case voice
        case video
        /// A shared file in its original form (`docs/file-sharing.md`); `text` is its caption.
        case file
    }

    struct ChatMessage: Identifiable, Equatable, Sendable {
        let id: UUID
        let peerUserID: UUID
        let senderUserID: UUID
        /// Caption, list preview ("Photo" / "Video" / "Voice message"), or transcript snippet.
        ///
        /// Mutable only so a bubble stored by a build without reply support can have its body
        /// re-read out of the reply envelope it was saved as (`MessageDecoder`).
        var text: String
        let createdAt: Date
        let isMine: Bool
        let deleted: Bool
        /// Outbound only; ignored for inbound.
        var receipt: MessageReceiptStatus
        var kind: ChatMessageKind
        var mediaObjectId: UUID?
        var imageWidth: Int?
        var imageHeight: Int?
        /// Full-resolution image bytes after explicit download (or local send).
        var imageData: Data?
        /// Small JPEG preview from the sealed envelope — shown before full download.
        var previewData: Data?
        /// Full media size in bytes (from payload) for the download chip.
        var mediaByteCount: Int?
        /// Decrypted voice bytes (m4a) when loaded.
        var voiceData: Data?
        /// Decrypted video bytes (mp4/mov) when loaded.
        var videoData: Data?
        /// Voice or video duration in milliseconds.
        var voiceDurationMs: Int?
        /// Amplitude envelope captured at record time, 0…255 per bar.
        /// Nil for messages sent before waveforms were part of the payload.
        var voiceWaveform: [UInt8]?
        /// On-device transcript (local or sealed in payload).
        var transcript: String?
        /// Set when an outbound send failed; bubble stays for retry.
        var sendError: String?
        /// True while this outbound message is waiting for network delivery.
        var pendingSync: Bool
        /// The message this one quotes (sealed inside the plaintext, never server metadata).
        var replyTo: MessageReplyReference?
        /// Link preview sealed with a text message (`lp`). When the preview has a large image,
        /// that image is this message's media blob: `mediaObjectId` / `imageData` /
        /// `previewData` (blurred placeholder) / `imageWidth` + `imageHeight` describe it.
        var linkPreview: LinkPreview?
        /// Everyone's reactions, oldest change first; removals stay as entries without an emoji
        /// (`MessageReaction`). Chips come from `ReactionMerge.chips`.
        var reactions: [MessageReaction]
        /// Server `created_at` for this row. Nil for a message that has not come from the
        /// server yet, and for threads saved before the cursor kept it.
        var createdAtWire: String?
        /// A file message's cleaned name (`SharedFile.cleanName`); its size is `mediaByteCount`.
        var fileName: String?
        /// The file's SHRF1 blob is on this device (`LocalFileStore`) — never the plaintext.
        var fileStored: Bool
        /// A PDF's page count from its payload (`pg`), when the sender sent one.
        var filePageCount: Int?
        /// An audio file's title and artist tags (`ti`, `ar`), cleaned on this device
        /// (`AudioFileText.cleanTag`). Its duration is `voiceDurationMs` (`d`), its cover
        /// `previewData` (`th`).
        var fileTitle: String?
        var fileArtist: String?
        /// A voice note's place in a take of several notes (`docs/voice-takes.md`); nil for an
        /// ordinary note. Kept on a failed note, so a retry seals the same place again.
        var voiceTake: VoiceTakePlace?

        init(
            id: UUID,
            peerUserID: UUID,
            senderUserID: UUID,
            text: String,
            createdAt: Date,
            createdAtWire: String? = nil,
            isMine: Bool,
            deleted: Bool,
            receipt: MessageReceiptStatus = .sent,
            kind: ChatMessageKind = .text,
            mediaObjectId: UUID? = nil,
            imageWidth: Int? = nil,
            imageHeight: Int? = nil,
            imageData: Data? = nil,
            previewData: Data? = nil,
            mediaByteCount: Int? = nil,
            voiceData: Data? = nil,
            videoData: Data? = nil,
            voiceDurationMs: Int? = nil,
            voiceWaveform: [UInt8]? = nil,
            transcript: String? = nil,
            sendError: String? = nil,
            pendingSync: Bool = false,
            replyTo: MessageReplyReference? = nil,
            linkPreview: LinkPreview? = nil,
            reactions: [MessageReaction] = [],
            fileName: String? = nil,
            fileStored: Bool = false,
            filePageCount: Int? = nil,
            fileTitle: String? = nil,
            fileArtist: String? = nil,
            voiceTake: VoiceTakePlace? = nil
        ) {
            self.id = id
            self.peerUserID = peerUserID
            self.senderUserID = senderUserID
            self.text = text
            self.createdAt = createdAt
            self.isMine = isMine
            self.deleted = deleted
            self.receipt = isMine ? receipt : .sent
            self.kind = kind
            self.mediaObjectId = mediaObjectId
            self.imageWidth = imageWidth
            self.imageHeight = imageHeight
            self.imageData = imageData
            self.previewData = previewData
            self.mediaByteCount = mediaByteCount
            self.voiceData = voiceData
            self.videoData = videoData
            self.voiceDurationMs = voiceDurationMs
            self.voiceWaveform = voiceWaveform
            self.transcript = transcript
            self.sendError = sendError
            self.pendingSync = pendingSync
            self.replyTo = replyTo
            self.linkPreview = linkPreview
            self.reactions = reactions
            self.createdAtWire = createdAtWire
            self.fileName = fileName
            self.fileStored = fileStored
            self.filePageCount = filePageCount
            self.fileTitle = fileTitle
            self.fileArtist = fileArtist
            self.voiceTake = voiceTake
        }

        /// A text message whose link preview carries a large image (Telegram's big layout).
        ///
        /// Human: The sender's copy holds the JPEG in `imageData` before the upload lands;
        /// everyone else knows it by the media id until the blob is downloaded.
        var hasLargeLinkImage: Bool {
            kind == .text && linkPreview != nil && (mediaObjectId != nil || imageData != nil)
        }

        /// The large link-preview image is on the server but not decrypted on this device yet.
        var needsLinkImageDownload: Bool {
            hasLargeLinkImage && imageData == nil && !deleted
        }

        /// Full media is not on device yet — show preview + download (Telegram-style).
        var needsMediaDownload: Bool {
            guard mediaObjectId != nil, !deleted else { return false }
            switch kind {
            case .image: return imageData == nil
            case .video: return videoData == nil
            // An unsupported type is never downloaded.
            case .file: return !fileStored && fileType != nil
            default: return false
            }
        }

        /// The file's type by the extension of its cleaned name; nil when unsupported.
        var fileType: SharedFile.FileType? {
            guard kind == .file, let fileName else { return nil }
            return SharedFile.type(forName: fileName)
        }

        /// A shared audio file (`docs/file-sharing.md` §11): it plays in the chat.
        var isAudioFile: Bool {
            fileType?.category == .audio
        }

        /// What an audio file is called in the bubble's quote, the chat list and notifications:
        /// `{title} – {artist}`, else the title, else the file name (§11.2).
        var audioDisplayTitle: String {
            AudioFileText.displayTitle(title: fileTitle, artist: fileArtist, fileName: fileName ?? "")
        }

        /// Poster/preview JPEG for the bubble (full image, payload thumb, or video poster).
        var displayPreviewData: Data? {
            if kind == .image, let imageData { return imageData }
            return previewData ?? imageData
        }

        /// Whether this bubble can be quoted at all.
        ///
        /// Human: A message that has not reached the server yet carries a client id the other
        /// side could never resolve, and a tombstone has nothing left to quote — no swipe for
        /// either. Notes are local but keep `.sent`, so replying inside Saved Messages works.
        var canBeQuoted: Bool {
            !deleted && !pendingSync && receipt != .failed && receipt != .sending
        }

        /// The quote a reply to this message carries.
        ///
        /// Agent: Sealed into the reply's plaintext; the snippet is clamped by
        /// `MessageReplyReference.init`.
        var replyReference: MessageReplyReference? {
            guard canBeQuoted else { return nil }
            let quotedKind: MessageReplyReference.Kind = switch kind {
            case .image: .image
            case .video: .video
            case .voice: .voice
            // An audio file quotes as audio (§1), labelled "Audio" by builds that know it.
            case .file: isAudioFile ? .audio : .file
            case .text: .text
            }
            // Media bubbles keep a stand-in label in `text` ("Photo", "Video", "Voice message");
            // the quote derives those from `kind`, so only a real caption is worth sealing.
            let quotedSnippet: String = switch kind {
            case .image: (text == "Photo" || text == "Media") ? "" : text
            case .video: (text == "Video" || text == "Media") ? "" : text
            case .voice: ""
            // A file is quoted by its name (old builds show `x` as text, the right fallback).
            case .file: isAudioFile ? audioDisplayTitle : (fileName ?? "")
            case .text: text
            }
            return MessageReplyReference(
                messageID: id,
                senderUserID: senderUserID,
                kind: quotedKind,
                snippet: quotedSnippet
            )
        }
    }

    /// Live progress of one media message's bytes, in either direction.
    ///
    /// Human: A 20 MB video spends seconds compressing and seconds uploading. Telegram shows
    /// one ring that fills across both, so the phases are modelled here rather than in the view.
    struct MediaTransfer: Equatable, Sendable {
        enum Phase: Equatable, Sendable {
            /// Compressing/exporting, before anything touches the network (upload only).
            case preparing
            /// Bytes on the wire.
            case transferring
            /// Decrypting, thumbnailing or sealing — real work, but no byte counter to show.
            case finishing
        }

        var phase: Phase
        var isUpload: Bool
        /// 0…1 within the current phase; nil until a length is known.
        var fraction: Double?
        /// Full payload size, for the "1.2 MB / 4.8 MB" readout.
        var totalBytes: Int?

        /// One 0…1 value for the ring, so compress → upload reads as a single continuous fill.
        var ringFraction: Double {
            switch phase {
            case .preparing: (fraction ?? 0) * Self.prepareShare
            case .transferring: isUpload
                ? Self.prepareShare + (fraction ?? 0) * (1 - Self.prepareShare)
                : (fraction ?? 0)
            case .finishing: 1
            }
        }

        /// No trustworthy number to draw — the ring spins instead of filling.
        var isIndeterminate: Bool {
            phase == .finishing || fraction == nil
        }

        /// Bytes already moved, for the readout under the ring.
        var movedBytes: Int? {
            guard let totalBytes, totalBytes > 0, phase == .transferring, let fraction else { return nil }
            return Int(Double(totalBytes) * fraction)
        }

        /// How much of the ring compression owns before the upload takes over.
        private static let prepareShare = 0.3
    }

    /// In-flight media transfers by message id (empty when nothing is moving).
    private(set) var mediaTransfers: [UUID: MediaTransfer] = [:]

    /// Signed-in account id, for views that have to tell "You" from the peer (reply quotes).
    /// Nil while signed out.
    var myUserID: UUID? { sessionController?.userID }
    var myUsername: String? { sessionController?.username }

    func bind(session: SessionController, crypto: CryptoController, calls: CallController? = nil) {
        sessionController = session
        cryptoController = crypto
        callController = calls
        realtime.setListener(.messaging) { [weak self] event in
            guard let self, self.realtimeActive else { return }
            self.handleRealtime(event)
        }
    }

    /// Loads the sealed offline cache into memory ahead of `start()`.
    ///
    /// Human: The lock screen calls this while it still says "Checking…". The load is
    /// synchronous disk + crypto work; left to `start()` it ran on the frame the unlock
    /// animation hands over to Chats, froze its last beat and inserted Chats empty.
    func prepareCachedState() {
        guard !hydratedAheadOfStart, let key = cryptoController?.material?.historyKey else { return }
        local.setHistoryKey(key)
        hydrateFromDisk()
        hydratedAheadOfStart = true
    }

    /// Drops what `prepareCachedState()` loaded when the unlock it was for did not go through.
    func discardPreparedCachedState() {
        guard hydratedAheadOfStart else { return }
        lockSensitiveMemory()
        clearInMemoryState()
    }

    func start() {
        guard let token = sessionController?.bearerToken else { return }
        local.setHistoryKey(cryptoController?.material?.historyKey)
        connectivity.start()
        offlineStatus.networkChanged(hasNetwork: connectivity.isOnline)
        // Paint cached chats/contacts immediately so offline / cold start feels instant.
        if hydratedAheadOfStart {
            hydratedAheadOfStart = false
        } else {
            hydrateFromDisk()
        }
        realtimeActive = true
        realtime.hold(.messaging, token: token)
        startPollingFallback()
        startContactsPolling()
        Task {
            await refreshContacts()
            await refreshConversations()
            await refreshPrivacySettings()
            await refreshServerConfig()
            await flushPendingSends()
            await refreshCallSecrets()
        }
    }

    /// Stops realtime work and drops in-memory UI state.
    ///
    /// - Parameter wipeDisk: When `true` (logout), also clears the 90-day local store, media,
    ///   plaintext, and ratchet sessions so another account never sees this data.
    ///   When `false`, the durable cache is kept for offline reopen after the same user unlocks.
    func stop(wipeDisk: Bool = true) {
        // Flush latest threads to disk before tearing down (same-user reopen / offline).
        if !wipeDisk {
            persistSnapshot()
        } else {
            cancelReactionWork()
        }
        stopActivity()
        if wipeDisk {
            clearLocalData()
        } else {
            clearInMemoryState()
        }
    }

    /// Stops polling, the socket, queued sends and every disk write, and drops what is in
    /// memory — without saving a last snapshot first.
    ///
    /// Human: The logout wipe calls this before it deletes anything: a snapshot written now would
    /// only be written to be deleted, and a poll landing mid-wipe would refill the stores.
    func haltForDeviceWipe() {
        cancelReactionWork()
        stopActivity()
        notesSync.reset()
        clearInMemoryState()
    }

    private func stopActivity() {
        pollTask?.cancel()
        pollTask = nil
        contactsPollTask?.cancel()
        contactsPollTask = nil
        outboundQueue.cancel()
        connectivity.stop()
        realtimeActive = false
        realtime.release(.messaging)
        activePeerID = nil
        // Drop (don't cancel) in-flight refreshes: without a token they no-op anyway, and
        // cancelling would surface a spurious network error on sign-out.
        contactsRefreshTask = nil
        conversationsRefreshTask = nil
        threadLoadTasks.values.forEach { $0.cancel() }
        threadLoadTasks.removeAll()
        threadLoadReconciles.removeAll()
        cancelHistoryPaging()
        // Next sign-in is a genuine first load again, so the skeleton is allowed back.
        hasLoadedContacts = false
        hasLoadedChats = false
        hasLoadedServerChats = false
        hasLoadedPrivacySettings = false
        privacySettings = PrivacySettingsDTO(allowPeerChatDelete: false)
        blockedUsers = []
        identityChanges = [:]
        verifiedPeers = []
        verifiedPeerIDs = []
        contactsError = nil
        chatsError = nil
        lastError = nil
        offlineStatus = OfflineStatus()
        lastPresenceSweep = nil
        local.setHistoryKey(nil)
    }

    /// Wipes in-memory lists and on-device message caches (plaintext, media, ratchets, peer keys).
    /// Called on sign-out so a restart never resurfaces another account’s data.
    func clearLocalData() {
        AudioFilePlayer.shared.reset()
        FileViewerPresenter.shared.dismissAll()
        PDFCardPreviewStore.shared.removeAll()
        PDFViewerSession.forgetAll()
        local.clear(userID: sessionController?.userID)
        // Notes deleted this session and the self conversation must not cross accounts.
        notesSync.reset()
        clearInMemoryState()
        peerKeys.clear()
        RatchetSessionStore.deleteAll()
        Self.deleteRetiredSenderTagWatermarks()
    }

    /// Retired store: builds from 2026-09-23 until untagged boxes were refused outright kept a
    /// per-sender watermark of the first tagged message, one Keychain item per sender under
    /// `<bundle id>.sender-tags`. Nothing reads them now, but installs that ran those builds
    /// still have them, so sign-out deletes them with the ratchets. The logout wipe's key step
    /// deletes every Keychain item as well; this covers `stop(wipeDisk: true)` on its own.
    private static func deleteRetiredSenderTagWatermarks() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "de.corespace.shroud") + ".sender-tags",
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func clearInMemoryState() {
        hydratedAheadOfStart = false
        contacts = []
        incomingRequests = []
        conversations = []
        threads = [:]
        clearAllTyping()
        presenceByUser = [:]
        unreadCountByPeer = [:]
        readThrough = [:]
        pendingMutes = [:]
        chatReadTasks.values.forEach { $0.cancel() }
        chatReadTasks = [:]
        chatReadsQueued = []
        chatReadRetries = []
        serverKeepsReadMarkers = true
        pendingMuteHolds = [:]
        reactionCursorCache = nil
        reactionsSeenLocally = [:]
        reactionRevisions = [:]
        identityChanges = [:]
        verifiedPeers = []
        verifiedPeerIDs = []
        isLoadingContacts = false
        isLoadingChats = false
    }

    /// Bumped when the app comes back to the front, so a background close that is still
    /// in flight does not tear down the socket the return just opened.
    private var foregroundEpoch = 0

    /// Call when the app returns to the foreground (history key must already be in memory).
    func handleAppBecameActive() {
        guard let token = sessionController?.bearerToken else { return }
        foregroundEpoch += 1
        // Re-bind history key after biometry unlock (start may have been skipped).
        if local.historyKey == nil, let key = cryptoController?.material?.historyKey {
            local.setHistoryKey(key)
            hydrateFromDisk()
        }
        offlineStatus.networkChanged(hasNetwork: connectivity.isOnline)
        realtimeActive = true
        NotificationsController.shared.setPushCoversBackground(false)
        realtime.noteFocus(true)
        realtime.hold(.messaging, token: token)
        Task { await realtime.deliverFocus() }
        if pollTask == nil { startPollingFallback() }
        if contactsPollTask == nil { startContactsPolling() }
        Task {
            await refreshContacts()
            await refreshConversations()
            await refreshPrivacySettings()
            await refreshServerConfig()
            if let peer = activePeerID, !NotesIdentity.isNotes(peer) {
                await loadThread(peerUserID: peer, reconcile: true)
            }
            await flushPendingSends()
        }
    }

    /// The app left the foreground. The server is told first, so a push goes out even if the
    /// socket's close never makes it off the device. A call keeps the socket (`keepSocket`).
    ///
    /// Human: A suspended app keeps its TCP connection open for a long time, and the server
    /// counted it in front all that while — so it sent no push, and calls and messages arrived
    /// unnoticed. `handleAppBecameActive` reconnects.
    /// Agent: KEEPS threads, caches and the history key (that is `lockSensitiveMemory`'s job).
    func leaveForeground(keepSocket: Bool) async {
        let epoch = foregroundEpoch
        realtime.noteFocus(false)
        let told = await realtime.deliverFocus()
        // The focus frame is accepted by URLSession before this returns; give it a moment
        // to leave the radio. A return to the app during the wait cancels the close.
        try? await Task.sleep(for: .milliseconds(200))
        guard epoch == foregroundEpoch else { return }
        NotificationsController.shared.setPushCoversBackground(told)
        guard !keepSocket else { return }
        pollTask?.cancel()
        pollTask = nil
        contactsPollTask?.cancel()
        contactsPollTask = nil
        realtimeActive = false
        realtime.release(.messaging)
        updateBadge()
        // `release` only hands the close to URLSession. Stay awake until it can leave the radio,
        // or iOS suspends the process with the server still seeing this phone as connected.
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// Clears decrypted threads and history key from RAM (sealed files stay on disk).
    /// Call when the app backgrounds so a seized unlocked device cannot read chats from memory.
    func lockSensitiveMemory() {
        // Reaction changes waiting for their batched save go to disk before the key leaves.
        flushReactionPersists()
        local.lockSensitiveMemory()
        hydratedAheadOfStart = false
        // Drop message bodies; keep conversation list shells for a less jarring re-unlock.
        threads = [:]
        // The self conversation id is memory-only per unlocked session; deleted notes stay deleted.
        notesSync.lock()
        clearAllTyping()
        unreadCountByPeer = [:]
        reactionCursorCache = nil
        activePeerID = nil
        threadLoadTasks.values.forEach { $0.cancel() }
        threadLoadTasks.removeAll()
        threadLoadReconciles.removeAll()
        cancelHistoryPaging()
        DecodedImageCache.removeAll()
        LinkPreviewImageCache.removeAll()
        PDFCardPreviewStore.shared.removeAll()
        PDFViewerSession.forgetAll()
        // An open file must not stay up over the lock screen; its plaintext goes with it.
        FileViewerPresenter.shared.dismissAll()
        // Nor may a shared audio file play on: it stops, and is checked again after the unlock.
        AudioFilePlayer.shared.lock()
    }

    /// Reacts to path changes (wired from RootView / scene phase optional).
    func handleConnectivityChanged(isOnline: Bool) {
        let wasOffline = isOffline
        offlineStatus.networkChanged(hasNetwork: isOnline)
        guard isOnline, wasOffline else { return }
        guard sessionController?.bearerToken != nil else { return }
        Task {
            await refreshContacts(force: true)
            await refreshConversations(force: true)
            if let peer = activePeerID, !NotesIdentity.isNotes(peer) {
                await loadThread(peerUserID: peer, reconcile: true)
            }
            await flushPendingSends()
        }
    }

    func setActivePeer(_ peerID: UUID?) {
        if activePeerID != peerID { activePeerID = peerID }
        if let peerID {
            if unreadCountByPeer[peerID] != 0 {
                unreadCountByPeer[peerID] = 0
                // Saved here: refreshes only save what they changed, so a restart would bring
                // the badge back.
                persistThread(peerID)
            }
            didReadChat(peerID)
        }
    }

    private func startPollingFallback() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            // When the WebSocket is down (or never connected), poll so messages still arrive.
            // While connected, a slower safety poll catches any missed events.
            var tick = 0
            var lastOnline = true
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled else { return }
                tick += 1
                let online = self.connectivity.isOnline
                if online != lastOnline {
                    lastOnline = online
                    self.handleConnectivityChanged(isOnline: online)
                } else {
                    self.offlineStatus.networkChanged(hasNetwork: online)
                }
                guard online else { continue }
                let wsUp = self.realtime.isConnected
                // Shown as offline with the socket up: ask at the fast pace too, so the banner
                // does not stay until the next safety poll.
                if !wsUp || self.isOffline {
                    await self.refreshConversations()
                    if let peer = self.activePeerID, !NotesIdentity.isNotes(peer) {
                        await self.loadThread(peerUserID: peer, reconcile: true)
                    }
                    await self.flushPendingSends()
                } else if tick % 5 == 0 {
                    // ~15s backup while realtime is healthy
                    await self.refreshConversations()
                    if let peer = self.activePeerID, !NotesIdentity.isNotes(peer) {
                        await self.loadThread(peerUserID: peer)
                    }
                }
            }
        }
    }

    /// Polls contact requests so invites appear even if the WebSocket is blocked.
    private func startContactsPolling() {
        contactsPollTask?.cancel()
        contactsPollTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                // 5s when offline/slow path; still light enough for multi-device invites.
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled else { return }
                tick += 1
                // While realtime is healthy, `contact.*` events already push invites through —
                // polling on top of that only churns the list, so keep a 30s safety net.
                guard !self.realtime.isConnected || tick % 6 == 0 else { continue }
                await self.refreshContacts()
            }
        }
    }

    func unreadCount(for peerID: UUID) -> Int {
        unreadCountByPeer[peerID] ?? 0
    }

    // MARK: - Contacts

    /// Reloads contacts + pending invites.
    ///
    /// Overlapping callers (poll, WS `contact.*`, view `.task`) share one fetch instead of
    /// each starting their own. Pass `force` after mutating server state — it waits out the
    /// in-flight fetch and then runs a fresh one, so the caller sees its own write.
    func refreshContacts(force: Bool = false) async {
        if let existing = contactsRefreshTask {
            await existing.value
            if !force { return }
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performContactsRefresh()
        }
        contactsRefreshTask = task
        await task.value
        if contactsRefreshTask == task { contactsRefreshTask = nil }
    }

    /// Every write below is guarded by an equality check: with `@Observable`, assigning an
    /// identical value still invalidates every view that reads it, and a poll that returns
    /// unchanged data would otherwise redraw the list a few times a second.
    private func performContactsRefresh() async {
        guard let token = sessionController?.bearerToken else {
            // Nothing to wait for without a token, so the first load is settled. Returning
            // with the flag still false left the skeleton shimmering with no request in
            // flight to ever clear it.
            hasLoadedContacts = true
            return
        }
        // Loading chrome belongs to the first load only; polls refresh in place.
        let showsLoading = !hasLoadedContacts
        if showsLoading { isLoadingContacts = true }
        defer {
            if showsLoading { isLoadingContacts = false }
            if !hasLoadedContacts { hasLoadedContacts = true }
        }
        do {
            async let listTask = contactsService.listContacts(token: token)
            async let requestsTask = contactsService.listIncomingRequests(token: token)
            // Await both before publishing so a half-failed refresh never lands.
            let listed = try await listTask
            let sorted = await applyContactNames(listed).sorted {
                $0.username.localizedCaseInsensitiveCompare($1.username) == .orderedAscending
            }
            let requests = (try await requestsTask).map(redactedRequest)
            let rosterChanged = contacts.map(\.userId) != sorted.map(\.userId)
            let changed = contacts != sorted || incomingRequests != requests
            if contacts != sorted { contacts = sorted }
            if incomingRequests != requests { incomingRequests = requests }
            if contactsError != nil { contactsError = nil }
            if lastError != nil { lastError = nil }
            // Rows are publishable now — don't hold the skeleton up for the presence fan-out.
            if !hasLoadedContacts { hasLoadedContacts = true }
            // Every tab switch and poll lands here; an unchanged roster has nothing to save.
            if changed { persistSnapshot() }
            // A new contact needs presence right away; otherwise stay on the slow sweep.
            await sweepPresenceIfNeeded(token: token, force: rosterChanged)
            // Their call secret has to exist before a locked phone can answer them.
            if rosterChanged {
                Task { await self.refreshCallSecrets() }
            }
        } catch {
            // Keep showing the last good local roster when the network is gone.
            if !contacts.isEmpty || !incomingRequests.isEmpty {
                if contactsError != nil { contactsError = nil }
                checkServerAfterFailure()
            } else {
                let message = SessionController.userMessage(for: error)
                if contactsError != message { contactsError = message }
                if lastError != message { lastError = message }
            }
        }
    }

    /// Bulk presence sweep, rate-limited to `presenceSweepInterval`.
    /// Between sweeps, `presence.update` events keep the rows current.
    private func sweepPresenceIfNeeded(token: String, force: Bool = false) async {
        if !force,
           let last = lastPresenceSweep,
           Date().timeIntervalSince(last) < presenceSweepInterval
        {
            return
        }
        lastPresenceSweep = Date()
        await refreshPresence(for: contacts.map(\.userId), token: token)
    }

    /// Fetches presence for many users (contacts list). Failures are skipped per user.
    func refreshPresence(for userIDs: [UUID], token: String? = nil) async {
        guard let token = token ?? sessionController?.bearerToken else { return }
        let service = contactsService
        var updates: [UUID: PresenceDTO] = [:]
        await withTaskGroup(of: (UUID, PresenceDTO)?.self) { group in
            for userID in userIDs {
                group.addTask {
                    guard let presence = try? await service.presence(
                        userID: userID,
                        token: token
                    ) else { return nil }
                    return (userID, presence)
                }
            }
            for await result in group {
                if let (userID, presence) = result {
                    updates[userID] = presence
                }
            }
        }
        // One assignment for the whole sweep — writing per user re-rendered the contacts
        // list once per contact, which is what made it strobe.
        var merged = presenceByUser
        for (userID, presence) in updates {
            merged[userID] = presence
        }
        if merged != presenceByUser { presenceByUser = merged }
    }

    /// What sending a contact request did, so the sheet can say so. Payloads are the
    /// other person's username, or the user-facing error.
    enum AddContactOutcome: Equatable, Sendable {
        /// The request is waiting for them; nothing shows in Contacts until they accept.
        case requested(String)
        /// They had already asked us, so the server accepted both at once.
        case added(String)
        case failed(String)
    }

    /// Resolves share code, username, UUID, or invite link and sends a contact request.
    func addContact(fromInvite raw: String) async -> AddContactOutcome {
        guard let token = sessionController?.bearerToken else {
            return .failed("Not signed in.")
        }
        guard let invite = ContactInviteParser.parse(raw) else {
            return .failed("Enter a share code, link, or user ID.")
        }
        do {
            let card: UserCardDTO
            switch invite {
            case let .userID(id):
                card = try await contactsService.getUser(userID: id, token: token)
            case let .shareCode(code):
                card = try await contactsService.getUserByShareCode(code, token: token)
            case .username:
                return .failed("Add someone with their QR code or share code.")
            }
            if card.id == sessionController?.userID {
                return .failed("You can't add yourself.")
            }
            let request = try await contactsService.createRequest(userID: card.id, token: token)
            await refreshContacts(force: true)
            return request.status == "accepted" ? .added(card.username) : .requested(card.username)
        } catch {
            return .failed(SessionController.userMessage(for: error))
        }
    }

    /// Looks a share code up. A username is not a way to find an account, so a miss stays a miss.
    nonisolated static func lookUpShareCode(
        _ code: String,
        byCode: @Sendable (String) async throws -> UserCardDTO
    ) async throws -> UserCardDTO {
        try await byCode(code)
    }

    /// The username a share code may really be: the (already normalized) code lower-cased, when
    /// that is a valid username (3–32 of `a-z`, `0-9`, `_`: the server's rule, the web's regex
    /// `^[a-z0-9_]{3,32}$`). Nil otherwise, e.g. for `MÜLLERHANS`.
    nonisolated static func usernameFallback(forShareCode code: String) -> String? {
        let name = code.lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_")
        guard (3 ... 32).contains(name.unicodeScalars.count),
              name.unicodeScalars.allSatisfy({ allowed.contains($0) })
        else { return nil }
        return name
    }

    /// Legacy UUID-only entry point (kept for call sites / tests).
    func addContact(byUserIDString raw: String) async -> AddContactOutcome {
        await addContact(fromInvite: raw)
    }

    /// Returns `nil` once the contact is in the roster, otherwise a user-facing error.
    @discardableResult
    func acceptRequest(_ request: ContactRequestDTO) async -> String? {
        guard let token = sessionController?.bearerToken else { return "Not signed in." }
        do {
            try await contactsService.acceptRequest(id: request.id, token: token)
            await refreshContacts(force: true)
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            lastError = message
            return message
        }
    }

    /// Returns `nil` once the request is gone, otherwise a user-facing error.
    @discardableResult
    func rejectRequest(_ request: ContactRequestDTO) async -> String? {
        guard let token = sessionController?.bearerToken else { return "Not signed in." }
        do {
            try await contactsService.rejectRequest(id: request.id, token: token)
            await refreshContacts(force: true)
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            lastError = message
            return message
        }
    }

    // MARK: - Chats

    /// See `refreshContacts(force:)` — same coalescing contract.
    func refreshConversations(force: Bool = false) async {
        if let existing = conversationsRefreshTask {
            await existing.value
            if !force { return }
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performConversationsRefresh()
        }
        conversationsRefreshTask = task
        await task.value
        if conversationsRefreshTask == task { conversationsRefreshTask = nil }
    }

    private func performConversationsRefresh() async {
        guard let token = sessionController?.bearerToken else {
            // See performContactsRefresh: settle the flag so the skeleton can't outlive the load.
            hasLoadedChats = true
            return
        }
        let showsLoading = !hasLoadedChats
        if showsLoading { isLoadingChats = true }
        defer {
            if showsLoading { isLoadingChats = false }
            if !hasLoadedChats { hasLoadedChats = true }
        }
        do {
            let list = applyingLocalChatState(
                applyingLocalReactionSeen(try await messagesService.listConversations(token: token))
            ).map(namedConversation)
            // Same-value writes still invalidate observers — only publish real changes.
            let changed = conversations != list
            if changed { conversations = list }
            if let first = list.first { serverKeepsReadMarkers = first.unreadCount != nil }
            adoptServerUnreadCounts(list)
            if !hasLoadedServerChats { hasLoadedServerChats = true }
            for peer in chatReadRetries where chatReadTasks[peer] == nil {
                sendChatRead(peer)
            }
            if chatsError != nil { chatsError = nil }
            if lastError != nil { lastError = nil }
            offlineStatus.chatListRefreshed(reachedServer: true)
            // Every tab switch lands here; an unchanged list has nothing to save.
            if changed { persistSnapshot() }
            // Something reacted to our messages while this chat is open: it is being seen.
            if let active = activePeerID, hasPendingUnseenReactions(active) {
                markReactionsSeen(peerUserID: active)
            }
        } catch {
            if !conversations.isEmpty || (threads[Self.notesPeerID]?.isEmpty == false) {
                if chatsError != nil { chatsError = nil }
                offlineStatus.chatListRefreshed(reachedServer: false)
            } else {
                let message = SessionController.userMessage(for: error)
                if chatsError != message { chatsError = message }
                if lastError != message { lastError = message }
            }
        }
    }

    /// Another request than the chat list's failed. It does not decide that the server is gone
    /// (`OfflineStatus`); it has the chat list ask right away instead of with the next poll.
    private func checkServerAfterFailure() {
        guard !isOffline else { return }
        Task { await refreshConversations() }
    }

    /// Loads (and decrypts) a peer's thread.
    ///
    /// The 3s poll, WS `message.new`, and the chat view's `.task` all land here. They share a
    /// single in-flight load per peer — duplicate fetches decrypt the same page twice and
    /// rewrite `threads`, which redraws every bubble. Callers still await real data.
    /// Loads a peer thread (or Notes): the newest page, then whatever is newer than what we hold.
    ///
    /// - Parameter activate: The chat is on screen: it becomes the active chat and its unread
    ///   badge clears. Pass false to reload a chat the user may not be in (an event about it).
    /// - Parameter reconcile: Walk back through messages this device already holds, so a delete
    ///   it missed (the socket was down) turns into "Message deleted". The safety poll while
    ///   the socket is up does not: that event already arrived.
    func loadThread(peerUserID: UUID, activate: Bool = true, reconcile: Bool = false) async {
        guard sessionController?.bearerToken != nil,
              sessionController?.userID != nil,
              cryptoController?.material != nil
        else {
            if NotesIdentity.isNotes(peerUserID), threads[peerUserID] == nil {
                threads[peerUserID] = []
            }
            return
        }

        if activate {
            if activePeerID != peerUserID { activePeerID = peerUserID }
            if NotesPolicy.policy(for: peerUserID).countsUnread, unreadCountByPeer[peerUserID] != 0 {
                unreadCountByPeer[peerUserID] = 0
            }
            if NotesPolicy.policy(for: peerUserID).showsReceipts { didReadChat(peerUserID) }
        }

        // Notes UI peer is a sentinel; API peer is the signed-in user (the self conversation).
        let apiPeer = sessionController?.userID.map {
            NotesIdentity.serverPeer(forStoreKey: peerUserID, me: $0)
        } ?? peerUserID
        let storePeer = peerUserID
        let taskKey = storePeer
        if NotesIdentity.isNotes(storePeer) {
            // Retry server deletes still owed, beside the load rather than in front of it: their
            // ids stay out of the pages meanwhile (`absorbHistoryPage`).
            Task { [weak self] in await self?.notesSync.flushPendingDeletes() }
        }

        if let existing = threadLoadTasks[taskKey] {
            let existingReconcile = threadLoadReconciles[taskKey] == true
            await existing.value
            if !reconcile || existingReconcile { return }
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performThreadLoad(apiPeerID: apiPeer, storePeerID: storePeer, reconcile: reconcile)
        }
        threadLoadTasks[taskKey] = task
        threadLoadReconciles[taskKey] = reconcile
        await task.value
        if threadLoadTasks[taskKey] == task {
            threadLoadTasks[taskKey] = nil
            threadLoadReconciles[taskKey] = nil
        }
        if activePeerID == storePeer { startOlderPrefetch(storePeer) }
    }

    /// Newest page on open and on each refresh: small, so a chat shows after one short decrypt.
    private static let firstPageSize = 40
    /// Older pages, walked in the background or as the reader scrolls up (server max is 100).
    private static let historyPageSize = 100
    /// Hard stop: 4000 messages (still clamped by 90-day retention).
    private static let historyMaxMessages = 4000
    /// Messages walked in behind the newest page before older ones wait for the reader.
    private static let olderPrefetchTarget = 300
    /// Pause between those background pages, so decrypting never competes with scrolling.
    private static let olderPrefetchPause: Duration = .milliseconds(600)

    /// One decoded history page.
    private struct HistoryPage {
        /// Chronological, annotations left out (they fold into their targets).
        var messages: [ChatMessage] = []
        /// The peer's ids (annotations included) the server may still want a delivery ack for.
        var inboundIDs: [UUID] = []
        /// Cursor for the page before this one; nil once the start (or retention) is reached.
        var older: HistoryCursor?
        /// Every id the server returned, to tell whether a refresh has met what we hold.
        var serverIDs: Set<UUID> = []
        /// Opened reactions per message; a message the page returned without any is absent.
        var reactions: [UUID: [MessageReaction]] = [:]
        /// The server's reaction `seq` as it read the page (`ReactionMerge.reconcile`); nil from
        /// a server without reactions, which leaves held reactions alone.
        var reactionSnapshot: Int64?
        /// Lowest `seq` of a record left out because its sender's key was out of reach: catch-up
        /// comes back for it (`publishHistoryPage`).
        var reactionUnopened: Int64?
        /// The server conversation the page came from (Notes remembers its self conversation).
        var conversationID: UUID?
    }

    private struct HistoryCursor {
        let createdAt: Date
        /// Server `created_at`. Paging with `createdAt` skips messages in the same millisecond.
        let createdAtWire: String
        let id: UUID
    }

    private var retentionCutoff: Date {
        Calendar.current.date(
            byAdding: .day,
            value: -LocalMessageStore.retentionDays,
            to: Date()
        ) ?? Date().addingTimeInterval(-TimeInterval(LocalMessageStore.retentionDays) * 86_400)
    }

    /// Fetches and decodes the page just older than `before` (the newest page when nil).
    private func fetchHistoryPage(
        apiPeerID: UUID,
        storePeerID: UUID,
        before: HistoryCursor?,
        limit: Int,
        token: String,
        me: UUID,
        material: IdentityKeyMaterial
    ) async throws -> HistoryPage {
        let isNotes = NotesIdentity.isNotes(storePeerID)
        let policy = NotesPolicy.policy(for: storePeerID)
        let cutoff = retentionCutoff
        let response = try await messagesService.listMessages(
            peerUserID: apiPeerID,
            token: token,
            limit: limit,
            beforeCreatedAt: before?.createdAtWire,
            beforeID: before?.id
        )

        // Server returns newest-first; reverse → chronological within this page.
        var page = HistoryPage()
        /// What the thread already shows per message, so a record at the same seq is reused
        /// instead of decrypted again. Built once, on the first message with reactions.
        var heldReactions: [UUID: [MessageReaction]]?
        page.messages.reserveCapacity(response.messages.count)
        for dto in response.messages.reversed() {
            page.serverIDs.insert(dto.id)
            let decoded = await decodeMessage(
                dto,
                me: me,
                material: material,
                token: token,
                chatPeerUserID: apiPeerID,
                forcePeerUserID: isNotes ? storePeerID : nil
            )
            let message = decoded.message
            // Delivery acks only for the peer's messages: one the server lists here under anyone
            // else's name, or whose sealed recipient is someone else, was not delivered to this
            // chat (security audit M7).
            let inbound = policy.showsReceipts && dto.senderUserId == apiPeerID && !decoded.refused
            if dto.contentType == MessageAnnotation.contentType {
                // Not a bubble: it attaches to a message; folded in after the merge.
                if let shared = MessageAnnotation.parseTranscript(message.text) {
                    pendingSharedTranscripts.note(shared.text, for: shared.messageID, inChat: storePeerID)
                }
                if inbound {
                    page.inboundIDs.append(dto.id)
                }
                continue
            }
            // Notes are re-keyed when the page is published (`NotesSync.absorbHistoryPage`).
            // Drop over-retention early so we don't publish then strip.
            if policy.prunedByRetention, message.createdAt < cutoff, !message.pendingSync {
                continue
            }
            page.messages.append(message)
            if inbound {
                page.inboundIDs.append(dto.id)
            }
            if let reactions = dto.reactions, !reactions.isEmpty, !message.deleted {
                // Only records for this very message, from the two people in this chat: a
                // record listed under another message, or from a stranger, is not shown.
                let reactors: Set<UUID> = [me, apiPeerID]
                var latest: [UUID: ReactionDTO] = [:]
                for record in reactions where record.messageId == dto.id && reactors.contains(record.userId) {
                    if (latest[record.userId]?.seq ?? .min) < record.seq { latest[record.userId] = record }
                }
                heldReactions = heldReactions ?? Dictionary(
                    (threads[storePeerID] ?? []).map { ($0.id, $0.reactions) },
                    uniquingKeysWith: { first, _ in first }
                )
                let opened = await openReactions(
                    Array(latest.values),
                    held: heldReactions?[dto.id] ?? [],
                    me: me,
                    material: material,
                    token: token
                )
                page.reactions[dto.id] = opened.reactions
                if let unopened = opened.unopened {
                    page.reactionUnopened = min(page.reactionUnopened ?? unopened, unopened)
                }
            }
        }
        page.reactionSnapshot = response.reactionSeq
        page.conversationID = response.conversationId

        let oldest = response.messages.last // newest-first from server → oldest of page
        let mayHaveMore = response.hasMore == true || response.messages.count >= limit
        if mayHaveMore, let oldest, oldest.createdAt >= cutoff {
            page.older = HistoryCursor(
                createdAt: oldest.createdAt,
                createdAtWire: oldest.createdAtWire,
                id: oldest.id
            )
        }
        return page
    }

    /// Merges a decoded page into the live thread (re-read, so sends made meanwhile stay).
    private func publishHistoryPage(_ page: HistoryPage, storePeerID: UUID) {
        // Notes: re-keyed now, after every await, so a note deleted while the page was in
        // flight is left out rather than brought back (`NotesSync.absorbHistoryPage`).
        let decoded = NotesIdentity.isNotes(storePeerID)
            ? notesSync.absorbHistoryPage(page.messages, conversationID: page.conversationID)
            : page.messages
        let currentThread = threads[storePeerID] ?? []
        var merged = pendingSharedTranscripts.fold(
            into: ThreadMessageMerge.mergeThread(
                decoded: decoded,
                previous: currentThread,
                pendingLocal: currentThread.filter(\.pendingSync)
            ),
            chat: storePeerID
        )
        if let snapshot = page.reactionSnapshot {
            for index in merged.indices where page.serverIDs.contains(merged[index].id) {
                guard !merged[index].deleted else { continue }
                let reconciled = ReactionMerge.reconcile(
                    held: merged[index].reactions,
                    page: page.reactions[merged[index].id] ?? [],
                    snapshot: snapshot
                )
                if reconciled != merged[index].reactions {
                    merged[index].reactions = reconciled
                }
            }
            // A change catch-up applied while this page was in flight, to a message the page
            // brings in, is not in the page: go back to the page's snapshot so the next
            // catch-up applies it again.
            if let cursor = reactionCursors()[storePeerID], snapshot < cursor {
                saveReactionCursor(snapshot, for: storePeerID)
            }
            // A catch-up still running may have skipped this page's messages (not held yet).
            if let floor = reactionCatchUpFloors[storePeerID], snapshot < floor {
                reactionCatchUpFloors[storePeerID] = snapshot
            }
            // A record the page left out (its sender's key out of reach) comes via catch-up.
            if let unopened = page.reactionUnopened {
                let below = unopened - 1
                if let cursor = reactionCursors()[storePeerID], below < cursor {
                    saveReactionCursor(below, for: storePeerID)
                }
                if let floor = reactionCatchUpFloors[storePeerID], below < floor {
                    reactionCatchUpFloors[storePeerID] = below
                }
            }
        }
        if threads[storePeerID] != merged {
            threads[storePeerID] = merged
        }
        // A delete whose event this device missed (one message, a chat deleted for both, a
        // deleted account) arrives here as a tombstone: purge and save as `tombstoneMessage` does.
        let deleted = ThreadMessageMerge.tombstonesToPurge(decoded: decoded, previous: currentThread)
        if !deleted.isEmpty {
            purgeLocalMessageArtifacts(messageIDs: deleted)
            persistThread(storePeerID)
        }
    }

    /// - Parameters:
    ///   - apiPeerID: Peer id for HTTP (`me` for Notes).
    ///   - storePeerID: Key in `threads` (sentinel for Notes).
    ///
    /// Opening a chat decodes only the newest page; `startOlderPrefetch` and the chat's scroll
    /// position bring in the rest (`loadOlderMessages`). A refresh walks back from the newest
    /// page only until it meets a message already held, so a poll costs one small page.
    /// Media bytes are **not** fetched here — bubbles call `ensureImageLoaded` /
    /// `ensureVoiceLoaded` when they appear.
    private func performThreadLoad(apiPeerID: UUID, storePeerID: UUID, reconcile: Bool) async {
        guard let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material
        else { return }

        let policy = NotesPolicy.policy(for: storePeerID)
        let held = (threads[storePeerID] ?? []).filter { !$0.pendingSync }
        let known = Set(held.map(\.id))
        // Oldest message already on this device. A reconcile walks until a page covers it.
        let heldTail = held.min { $0.createdAt < $1.createdAt }

        do {
            var before: HistoryCursor?
            var fetched = 0
            var pendingDeliveryIDs: [UUID] = []
            var newestReactionSnapshot: Int64?

            while true {
                let limit = fetched == 0 ? Self.firstPageSize : Self.historyPageSize
                let page = try await fetchHistoryPage(
                    apiPeerID: apiPeerID,
                    storePeerID: storePeerID,
                    before: before,
                    limit: limit,
                    token: token,
                    me: me,
                    material: material
                )
                if fetched == 0 { newestReactionSnapshot = page.reactionSnapshot }
                fetched += limit
                // Publish each page as it lands so the newest messages show at once.
                publishHistoryPage(page, storePeerID: storePeerID)
                pendingDeliveryIDs += page.inboundIDs.filter { !known.contains($0) }

                guard let older = page.older else {
                    olderHistoryExhausted.insert(storePeerID)
                    break
                }
                // A first open stops at the newest page and leaves the rest to older paging.
                // A refresh stops where it meets what we already hold. A reconcile keeps going
                // until that walk has covered the oldest message we hold, so a delete missed
                // while the socket was down is applied there too.
                if known.isEmpty { olderHistoryExhausted.remove(storePeerID) }
                let coveredHeldTail: Bool = {
                    guard let heldTail else { return true }
                    if page.serverIDs.contains(heldTail.id) { return true }
                    if let older = page.older, older.createdAt < heldTail.createdAt { return true }
                    return false
                }()
                let caughtUp = reconcile ? coveredHeldTail : !page.serverIDs.isDisjoint(with: known)
                if known.isEmpty || caughtUp || fetched >= Self.historyMaxMessages {
                    break
                }
                before = older
            }

            // Delivery acks after the visible thread is populated (don't stall first paint).
            if policy.showsReceipts {
                for id in pendingDeliveryIDs {
                    try? await messagesService.markDelivered(messageID: id, token: token)
                }
                // Read receipts only for the chat on screen, not for a reload of another one:
                // the read marker sends them, and clears the chat on our other devices.
                if activePeerID == storePeerID {
                    didReadChat(storePeerID)
                }
            }
            if policy.showsPresence {
                if let presence = try? await contactsService.presence(
                    userID: apiPeerID,
                    token: token
                ),
                   presenceByUser[apiPeerID] != presence
                {
                    presenceByUser[apiPeerID] = presence
                }
            }
            if let newestReactionSnapshot {
                await catchUpReactions(
                    apiPeerID: apiPeerID,
                    storePeerID: storePeerID,
                    newestSnapshot: newestReactionSnapshot,
                    token: token
                )
            }
            if activePeerID == storePeerID, hasPendingUnseenReactions(storePeerID) {
                markReactionsSeen(peerUserID: storePeerID)
            }
            if lastError != nil { lastError = nil }
            persistThread(storePeerID)
        } catch {
            if threads[storePeerID]?.isEmpty != false {
                let message = SessionController.userMessage(for: error)
                if lastError != message { lastError = message }
            } else {
                checkServerAfterFailure()
                if lastError != nil { lastError = nil }
            }
        }
    }

    /// Whether the server may still hold messages older than the thread's oldest.
    func hasOlderHistory(for peerUserID: UUID) -> Bool {
        !olderHistoryExhausted.contains(peerUserID)
    }

    /// Whether an older page is being fetched for this chat right now.
    func isLoadingOlderHistory(for peerUserID: UUID) -> Bool {
        loadingOlderPeerIDs.contains(peerUserID)
    }

    /// Fetches the page just older than the thread's oldest message and merges it in.
    /// One in flight per peer; the background prefetch and the reader's scrolling share it.
    func loadOlderMessages(peerUserID: UUID) async {
        guard !olderHistoryExhausted.contains(peerUserID) else { return }
        if let running = olderLoadTasks[peerUserID] {
            await running.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performOlderLoad(storePeerID: peerUserID)
        }
        olderLoadTasks[peerUserID] = task
        loadingOlderPeerIDs.insert(peerUserID)
        await task.value
        if olderLoadTasks[peerUserID] == task {
            olderLoadTasks[peerUserID] = nil
            loadingOlderPeerIDs.remove(peerUserID)
        }
    }

    private func performOlderLoad(storePeerID: UUID) async {
        // The newest page decides where older paging starts; let it land first.
        if let initial = threadLoadTasks[storePeerID] { await initial.value }
        guard let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material,
              let thread = threads[storePeerID],
              let oldest = thread.first(where: { !$0.pendingSync })
        else { return }
        let apiPeer = NotesIdentity.serverPeer(forStoreKey: storePeerID, me: me)
        let known = Set(thread.lazy.map(\.id))

        do {
            let page = try await fetchHistoryPage(
                apiPeerID: apiPeer,
                storePeerID: storePeerID,
                before: HistoryCursor(
                    createdAt: oldest.createdAt,
                    createdAtWire: oldest.createdAtWire
                        ?? ISO8601DateFormatter.string(fromAPI: oldest.createdAt),
                    id: oldest.id
                ),
                limit: Self.historyPageSize,
                token: token,
                me: me,
                material: material
            )
            guard !Task.isCancelled, threads[storePeerID] != nil else { return } // locked meanwhile
            publishHistoryPage(page, storePeerID: storePeerID)
            if page.older == nil || (threads[storePeerID]?.count ?? 0) >= Self.historyMaxMessages {
                olderHistoryExhausted.insert(storePeerID)
            }
            if NotesPolicy.policy(for: storePeerID).showsReceipts {
                for id in page.inboundIDs where !known.contains(id) {
                    try? await messagesService.markDelivered(messageID: id, token: token)
                }
            }
            persistThread(storePeerID)
        } catch {
            // The cursor is the thread itself: the next scroll to the top tries again.
        }
    }

    /// Walks a few older pages in behind the newest one while the chat stays open, one at a
    /// time with a pause between them. Past `olderPrefetchTarget` it waits for the reader.
    private func startOlderPrefetch(_ peerID: UUID) {
        guard olderPrefetchTasks[peerID] == nil else { return }
        olderPrefetchTasks[peerID] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.olderPrefetchPause)
                guard let self, !Task.isCancelled,
                      self.activePeerID == peerID,
                      self.hasOlderHistory(for: peerID)
                else { break }
                let before = self.threads[peerID]?.count ?? 0
                guard before < Self.olderPrefetchTarget else { break }
                await self.loadOlderMessages(peerUserID: peerID)
                // Offline or nothing new: stop rather than spin; scrolling retries.
                if (self.threads[peerID]?.count ?? 0) <= before { break }
            }
            self?.olderPrefetchTasks[peerID] = nil
        }
    }

    /// Stops all history paging and forgets what was learned (threads are being dropped).
    private func cancelHistoryPaging() {
        olderLoadTasks.values.forEach { $0.cancel() }
        olderLoadTasks.removeAll()
        olderPrefetchTasks.values.forEach { $0.cancel() }
        olderPrefetchTasks.removeAll()
        olderHistoryExhausted.removeAll()
        loadingOlderPeerIDs.removeAll()
    }

    /// Sends a text message, optionally quoting an earlier one and carrying a link preview.
    ///
    /// Human: A preview with a large image goes out as a media message whose blob is that image
    /// (the envelope is far too small for it). If that upload fails, or we are offline, the
    /// message still goes — as text with the small inline thumbnail — rather than being held
    /// back by a website's picture.
    /// Agent: `replyTo` and `linkPreview` are sealed into the plaintext
    /// (`MessageTextPayload.wire` / `MediaMessagePayload.lp`); the request body gains nothing
    /// the server can read. The preview was fetched by `LinkPreviewFetcher` on this device.
    func sendText(
        _ text: String,
        to peerUserID: UUID,
        replyTo: MessageReplyReference? = nil,
        linkPreview: LinkPreviewAttachment? = nil
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if NotesIdentity.isNotes(peerUserID) {
            // Notes sync as text, so their preview is always the inline (small) one.
            await appendAndSyncNote(
                text: trimmed,
                replyTo: replyTo,
                linkPreview: linkPreview?.preview
            )
            return
        }

        guard let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material
        else { return }

        // The large layout needs an upload; offline, fall straight back to the inline thumbnail.
        let largeImage = connectivity.isOnline ? linkPreview?.largeImage : nil
        let optimisticID = UUID()
        let optimistic = ChatMessage(
            id: optimisticID,
            peerUserID: peerUserID,
            senderUserID: me,
            text: trimmed,
            createdAt: Date(),
            isMine: true,
            deleted: false,
            receipt: .sending,
            imageWidth: largeImage == nil ? nil : linkPreview?.largeImageWidth,
            imageHeight: largeImage == nil ? nil : linkPreview?.largeImageHeight,
            imageData: largeImage,
            pendingSync: true,
            replyTo: replyTo,
            linkPreview: linkPreview?.preview
        )
        var optimisticThread = threads[peerUserID] ?? []
        optimisticThread.append(optimistic)
        threads[peerUserID] = optimisticThread
        persistSnapshot()

        // Offline: keep the bubble and flush when connectivity returns.
        if !connectivity.isOnline {
            offlineStatus.networkChanged(hasNetwork: false)
            return
        }

        if let linkPreview, largeImage != nil {
            do {
                try await deliverLinkWithImage(
                    messageID: optimisticID,
                    text: trimmed,
                    attachment: linkPreview,
                    peerUserID: peerUserID,
                    me: me,
                    material: material,
                    token: token,
                    replyTo: replyTo
                )
                await refreshConversations(force: true)
                lastError = nil
                return
            } catch {
                // Keep the message, lose the big picture: the text send below carries the
                // small thumbnail instead.
                dropLargeLinkImage(messageID: optimisticID, peerUserID: peerUserID)
            }
        }

        do {
            try await deliverPendingText(
                messageID: optimisticID,
                text: trimmed,
                peerUserID: peerUserID,
                me: me,
                material: material,
                token: token,
                replyTo: replyTo,
                linkPreview: linkPreview?.preview
            )
            await refreshConversations(force: true)
            lastError = nil
        } catch {
            // Keep the bubble for later flush / retry instead of dropping the draft.
            if var list = threads[peerUserID],
               let idx = list.firstIndex(where: { $0.id == optimisticID })
            {
                list[idx].receipt = .sending
                list[idx].pendingSync = true
                list[idx].sendError = nil
                threads[peerUserID] = list
            }
            checkServerAfterFailure()
            persistSnapshot()
            lastError = SessionController.userMessage(for: error)
        }
    }

    /// Sends a text message whose link preview has a large image: the image is encrypted and
    /// uploaded like a photo, and the message goes out as a `t: "link"` media message.
    ///
    /// Human: To the server this is indistinguishable from a photo with a caption. The recipient
    /// downloads the blob from Shroud's server — never from the website.
    /// Agent: CALLS MediaCrypto.sealFile (fresh AES key, sealed into the payload), uploads the
    /// ciphertext, seals `MediaMessagePayload(t: link, c: text, lp: preview)`. Re-keys the
    /// optimistic bubble to `dto.id` (see `server-rekeys-sent-messages`).
    @discardableResult
    private func deliverLinkWithImage(
        messageID: UUID,
        text: String,
        attachment: LinkPreviewAttachment,
        peerUserID: UUID,
        me: UUID,
        material: IdentityKeyMaterial,
        token: String,
        replyTo: MessageReplyReference?
    ) async throws -> ChatMessage {
        guard let image = attachment.largeImage else { throw MediaCrypto.MediaError.imageEncodeFailed }
        let width = attachment.largeImageWidth ?? MediaCrypto.pixelSize(for: image)?.width ?? 0
        let height = attachment.largeImageHeight ?? MediaCrypto.pixelSize(for: image)?.height ?? 0
        let (fileKey, sealedFile) = try MediaCrypto.sealFile(image)
        let upload = try await mediaService.createUpload(
            sizeBytes: sealedFile.count,
            contentType: "application/octet-stream",
            token: token
        )
        try await mediaService.uploadContent(mediaID: upload.mediaObjectId, data: sealedFile, token: token)

        // The blob is the big picture; the payload keeps only a tiny blurred placeholder.
        let preview = attachment.preview.withoutThumbnail()
        let placeholder = MediaCrypto.chatPreviewJPEG(from: image)
        let peerPub = try await peerIdentityForSending(peerUserID: peerUserID, token: token)
        let (payloadData, sealed, usedPlaceholder) = try Self.sealMediaPayload(
            kind: MediaMessagePayload.kindLink,
            mime: "image/jpeg",
            width: width,
            height: height,
            fileKey: fileKey,
            caption: text,
            durationMs: nil,
            previewJPEG: placeholder,
            mediaByteCount: image.count,
            peerUserID: peerUserID,
            peerPub: peerPub,
            material: material,
            me: me,
            replyTo: replyTo,
            linkPreview: preview
        )
        let dto = try await messagesService.send(
            SendMessageRequest(
                peerUserId: peerUserID,
                clientMessageId: messageID,
                contentType: "media",
                ciphertext: sealed.base64EncodedString(),
                mediaObjectId: upload.mediaObjectId
            ),
            token: token
        )
        local.saveSealedMedia(messageID: dto.id, data: image)
        if dto.id != messageID {
            local.removeCaches(messageIDs: [messageID])
        }
        // The payload holds the blob key. A replay keeps the server row's key, not this upload's.
        let storedBlob = try cacheSentPayload(
            dto: dto,
            uploadedMediaObjectId: upload.mediaObjectId,
            payload: payloadData,
            peerUserID: peerUserID,
            material: material
        )

        let sent = ChatMessage(
            id: dto.id,
            peerUserID: peerUserID,
            senderUserID: me,
            text: text,
            createdAt: dto.createdAt,
            createdAtWire: dto.createdAtWire,
            isMine: true,
            deleted: false,
            receipt: receiptStatus(from: dto),
            mediaObjectId: storedBlob,
            imageWidth: width,
            imageHeight: height,
            imageData: image,
            previewData: usedPlaceholder,
            mediaByteCount: image.count,
            replyTo: replyTo,
            linkPreview: preview
        )
        if var list = threads[peerUserID],
           let idx = list.firstIndex(where: { $0.id == messageID })
        {
            list[idx] = sent
            threads[peerUserID] = list
        } else {
            var list = threads[peerUserID] ?? []
            if !list.contains(where: { $0.id == sent.id }) {
                list.append(sent)
                threads[peerUserID] = list
            }
        }
        persistSnapshot()
        return sent
    }

    /// Switches an unsent link bubble to the small layout (its inline thumbnail).
    private func dropLargeLinkImage(messageID: UUID, peerUserID: UUID) {
        guard var list = threads[peerUserID],
              let idx = list.firstIndex(where: { $0.id == messageID })
        else { return }
        list[idx].imageData = nil
        list[idx].imageWidth = nil
        list[idx].imageHeight = nil
        list[idx].mediaObjectId = nil
        threads[peerUserID] = list
        persistSnapshot()
    }

    /// Deletes a message here and on the server. Returns a user-facing error, or nil on success.
    ///
    /// The server call goes first: `.me` is durable as a hide row, so applying it locally
    /// before the round-trip would let the next history page resurrect the bubble.
    func deleteMessage(_ message: ChatMessage, scope: MessageDeleteScope) async -> String? {
        if NotesIdentity.isNotes(message.peerUserID) {
            return await deleteNote(message)
        }

        // Never reached the server — nothing to delete there. Dropping it from `threads`
        // also takes it out of the outbound queue, which is derived from these lists.
        if message.pendingSync || message.receipt == .failed {
            removeMessageLocally(messageID: message.id, peerUserID: message.peerUserID)
            await refreshConversations(force: true)
            return nil
        }

        guard let token = sessionController?.bearerToken else {
            return "Sign in to delete messages."
        }

        do {
            try await messagesService.delete(messageID: message.id, scope: scope, token: token)
        } catch {
            let text = SessionController.userMessage(for: error)
            lastError = text
            return text
        }

        switch scope {
        case .me:
            removeMessageLocally(messageID: message.id, peerUserID: message.peerUserID)
        case .everyone:
            // Server keeps the row as a tombstone, so match it rather than dropping the
            // bubble — otherwise the next load would pop "Message deleted" back in.
            tombstoneMessage(messageID: message.id, peerUserID: message.peerUserID)
        }
        lastError = nil
        await refreshConversations(force: true)
        return nil
    }

    /// Deletes a note locally and hard-deletes it on the server (including media blobs).
    ///
    /// Human: Notes are the self conversation (`peer_user_id = self`); the server permanently
    /// removes the row and its media, and tells our other devices. A note still sending has no
    /// server copy yet: it disappears at once, and its send deletes the server copy when it
    /// lands (`adoptSentNote`). A sent note goes from the server first, so a failed delete
    /// leaves it readable here. A note that never reached the server answers 404.
    /// Agent: HTTP DELETE /messages/:id?scope=me (skipped while sending or offline); then
    /// CALLS notesSync.removeLocally, which purges media, plaintext, decode cache and transfers.
    private func deleteNote(_ message: ChatMessage) async -> String? {
        let pending = message.pendingSync
            || message.receipt == .sending
            || message.receipt == .failed
            || notesSync.isSending(message.id)
        if !pending, let token = sessionController?.bearerToken, connectivity.isOnline {
            do {
                try await messagesService.delete(messageID: message.id, scope: .me, token: token)
            } catch let APIError.server(_, _, statusCode, _) where statusCode == 404 {
                // Local-only note (written offline, or never mirrored).
            } catch {
                let text = SessionController.userMessage(for: error)
                lastError = text
                return text
            }
        }
        notesSync.removeLocally(messageID: message.id)
        // Clear list preview residue for Notes.
        await refreshConversations(force: true)
        return nil
    }

    /// Drops a message from its thread and purges its cached plaintext / media bytes.
    private func removeMessageLocally(messageID: UUID, peerUserID: UUID) {
        guard var list = threads[peerUserID] else {
            purgeLocalMessageArtifacts(messageIDs: [messageID])
            return
        }
        let before = list.count
        list.removeAll { $0.id == messageID }
        guard list.count != before else {
            purgeLocalMessageArtifacts(messageIDs: [messageID])
            return
        }
        threads[peerUserID] = list
        purgeLocalMessageArtifacts(messageIDs: [messageID])
        persistThread(peerUserID)
    }

    /// Scrubs every on-device artifact for the given message ids.
    ///
    /// Sealed media files, sealed plaintext (payload keys), decode cache bitmaps, hydrate
    /// tasks, and transfer progress rings — so delete leaves nothing recoverable.
    private func purgeLocalMessageArtifacts(messageIDs: [UUID]) {
        guard !messageIDs.isEmpty else { return }
        local.removeCaches(messageIDs: messageIDs)
        DecodedImageCache.remove(ids: messageIDs)
        LinkPreviewImageCache.remove(ids: messageIDs)
        PDFCardPreviewStore.shared.remove(ids: messageIDs)
        for id in messageIDs {
            // A voice note that was playing has no player left once its bubble is a tombstone.
            VoicePlaybackCoordinator.shared.stopIfActive(id)
            // Nor a shared audio file, whose blob goes now.
            AudioFilePlayer.shared.forget([id])
            // Nor does an open file: its preview or share sheet closes with it.
            FileViewerPresenter.shared.dismiss(messageID: id)
            mediaHydrateTasks[id]?.cancel()
            mediaHydrateTasks[id] = nil
            endTransfer(id)
        }
    }

    /// Replaces a message with the same tombstone a history page would merge in for it.
    private func tombstoneMessage(messageID: UUID, peerUserID: UUID) {
        guard var list = threads[peerUserID],
              let idx = list.firstIndex(where: { $0.id == messageID }),
              !list[idx].deleted
        else { return }
        list[idx] = ThreadMessageMerge.tombstone(of: list[idx])
        threads[peerUserID] = list
        // Media + payload keys must not survive an unsend.
        purgeLocalMessageArtifacts(messageIDs: [messageID])
        persistThread(peerUserID)
    }

    /// Which thread holds a message id (delete events carry no peer id).
    private func peerID(forMessage messageID: UUID) -> UUID? {
        threads.first { $0.value.contains { $0.id == messageID } }?.key
    }

    // MARK: - Whole-chat delete

    /// What a chat delete actually did, so the UI can say so honestly.
    enum ChatDeleteOutcome: Equatable, Sendable {
        /// `.me` scope, or a chat that only ever existed on this device.
        case clearedForMe
        /// `.everyone` and the peer allowed it — the chat is gone on both sides.
        case clearedForBoth
        /// `.everyone` but the peer withheld consent: our messages became "Message deleted"
        /// for them, and their own messages stay in their copy of the chat.
        case unsentForPeer
        case failed(String)
    }

    /// Deletes an entire chat here and on the server.
    ///
    /// Human: The contact stays, whichever scope is used. Notes have no second party, so they
    /// only accept `.me` (`NotesPolicy.allowsDeleteForEveryone`).
    /// Agent: CALLS MessagesService.deleteConversation; WRITES threads/conversations;
    /// purges the sealed plaintext + media caches of every message it drops.
    func deleteConversation(
        peerUserID: UUID,
        scope: ConversationDeleteScope
    ) async -> ChatDeleteOutcome {
        let isNotes = NotesIdentity.isNotes(peerUserID)
        if !NotesPolicy.policy(for: peerUserID).allowsDeleteForEveryone, scope == .everyone {
            return .failed("Notes can only be deleted for you.")
        }
        guard let token = sessionController?.bearerToken, let me = sessionController?.userID else {
            return .failed("Sign in to delete chats.")
        }

        // Notes are a self-conversation on the wire; every other chat is keyed by the peer.
        let apiPeer = isNotes ? me : peerUserID

        let response: DeleteConversationResponse
        do {
            response = try await messagesService.deleteConversation(
                peerUserID: apiPeer,
                scope: scope,
                token: token
            )
        } catch let APIError.server(_, _, statusCode, _) where statusCode == 404 {
            // Peer account is gone, or the chat never reached the server — clearing the
            // local copy is still the right outcome.
            clearChatLocally(peerUserID: peerUserID)
            return .clearedForMe
        } catch {
            let text = SessionController.userMessage(for: error)
            lastError = text
            return .failed(text)
        }

        clearChatLocally(peerUserID: peerUserID)
        lastError = nil

        await refreshConversations(force: true)

        switch scope {
        case .me:
            return .clearedForMe
        case .everyone:
            return response.clearedForPeer ? .clearedForBoth : .unsentForPeer
        }
    }

    /// Drops a whole thread from memory, disk, and the chat list, purging its caches.
    ///
    /// Agent: WRITES threads/conversations/unreadCountByPeer; CALLS local.removeCaches +
    /// persistThread. Notes keep their list row (it is a fixture, not a server conversation).
    private func clearChatLocally(peerUserID: UUID) {
        threadLoadTasks[peerUserID]?.cancel()
        threadLoadTasks[peerUserID] = nil
        threadLoadReconciles[peerUserID] = nil

        if NotesIdentity.isNotes(peerUserID) {
            // Strays under my own id included; notes still sending stay deleted when they land.
            notesSync.clearLocally()
        } else {
            let messageIDs = (threads[peerUserID] ?? []).map(\.id)
            threads[peerUserID] = []
            if !messageIDs.isEmpty {
                purgeLocalMessageArtifacts(messageIDs: messageIDs)
            }
        }
        if unreadCountByPeer[peerUserID] != nil {
            unreadCountByPeer[peerUserID] = nil
        }
        if !NotesIdentity.isNotes(peerUserID) {
            conversations.removeAll { $0.peer.id == peerUserID }
            setPeerTyping(peerUserID, false)
        }
        persistThread(peerUserID)
    }

    // MARK: - Privacy settings

    /// Loads the account's privacy flags. Silent on failure: an unreachable server must not
    /// flip a consent switch, so the last known values stand.
    func refreshPrivacySettings() async {
        guard let token = sessionController?.bearerToken else { return }
        guard let settings = try? await privacyService.settings(token: token) else { return }
        adoptPrivacySettings(settings)
        if !hasLoadedPrivacySettings { hasLoadedPrivacySettings = true }
    }

    /// Writes the consent flag. Returns a user-facing error, or nil on success.
    func setAllowsPeerChatDelete(_ value: Bool) async -> String? {
        await updatePrivacySettings(UpdatePrivacySettingsBody(allowPeerChatDelete: value))
    }

    /// Writes the fields set in `change`. Returns a user-facing error, or nil on success; the
    /// local values only move once the server confirms, so a toggle can never lie.
    func updatePrivacySettings(_ change: UpdatePrivacySettingsBody) async -> String? {
        guard let token = sessionController?.bearerToken else {
            return "Sign in to change privacy settings."
        }
        do {
            let settings = try await privacyService.update(change, token: token)
            adoptPrivacySettings(settings)
            hasLoadedPrivacySettings = true
            lastError = nil
            return nil
        } catch {
            let text = SessionController.userMessage(for: error)
            lastError = text
            return text
        }
    }

    /// Replaces the account's share code, so QR codes and links handed out so far stop working.
    /// Returns a user-facing error, or nil once the new code is in the session.
    func rotateShareCode() async -> String? {
        guard let sessionController, let token = sessionController.bearerToken else {
            return "Sign in to reset your QR code."
        }
        do {
            let code = try await privacyService.rotateShareCode(token: token)
            // `/auth/me` carries the new code; this is the one path that saves session fields.
            await sessionController.validateSessionIfNeeded()
            lastError = nil
            // The old code is already gone on the server; say so rather than show it as current.
            guard sessionController.shareCode == code else {
                return "Your QR code was reset. It shows here once Shroud reconnects."
            }
            return nil
        } catch {
            let text = SessionController.userMessage(for: error)
            lastError = text
            return text
        }
    }

    /// Applies confirmed flags, and what a change means for what is already on screen.
    ///
    /// Human: The server enforces all three switches in both directions, so these are only
    /// about the leftovers of the old state: ticks already drawn as read, a typing indicator
    /// mid-flight, presence fetched before the change.
    private func adoptPrivacySettings(_ settings: PrivacySettingsDTO) {
        let previous = privacySettings
        guard settings != previous else { return }
        privacySettings = settings

        if previous.sendReadReceipts, !settings.sendReadReceipts {
            hideReadTicks()
        }
        if previous.sendTyping, !settings.sendTyping {
            stopTyping()
            stopRecording()
            for peer in typingPeerIDs.union(recordingPeerIDs) {
                setPeerTyping(peer, false)
                setPeerRecording(peer, false)
            }
        }
        if previous.sharePresence != settings.sharePresence {
            // Hidden now: everyone reads as offline and never seen. Shown again: fetch afresh.
            presenceByUser = [:]
            lastPresenceSweep = nil
            if settings.sharePresence, let token = sessionController?.bearerToken {
                Task { await sweepPresenceIfNeeded(token: token, force: true) }
            }
        }
    }

    /// Read receipts were turned off: the server no longer reports contacts' reads, but ticks
    /// already drawn as read on older pages would never be refreshed, so they step back here.
    private func hideReadTicks() {
        for (peerID, thread) in threads {
            guard thread.contains(where: { $0.isMine && $0.receipt == .read }) else { continue }
            threads[peerID] = thread.map { message in
                guard message.isMine, message.receipt == .read else { return message }
                var copy = message
                copy.receipt = .delivered
                return copy
            }
            persistThread(peerID)
        }
    }

    // MARK: - Blocking

    func refreshBlocks() async {
        guard let token = sessionController?.bearerToken else { return }
        guard let list = try? await blocksService.list(token: token) else { return }
        if blockedUsers != list { blockedUsers = list }
    }

    /// Blocks a user. Returns a user-facing error, or nil on success.
    ///
    /// Human: Deleting a chat leaves the contact in place, so either of you can still message.
    /// Blocking is separate: it removes the contact and stops new requests.
    /// Agent: CALLS BlocksService.block (server also drops contacts + cancels requests);
    /// WRITES contacts/blockedUsers; REFRESHES contacts and chats.
    func blockUser(_ userID: UUID, username: String) async -> String? {
        guard let token = sessionController?.bearerToken else {
            return "Sign in to block contacts."
        }
        do {
            try await blocksService.block(userID: userID, token: token)
        } catch {
            let text = SessionController.userMessage(for: error)
            lastError = text
            return text
        }
        contacts.removeAll { $0.userId == userID }
        setPeerTyping(userID, false)
        lastError = nil
        await refreshBlocks()
        await refreshContacts(force: true)
        await refreshConversations(force: true)
        return nil
    }

    /// Lifts a block. Contacts are **not** restored — the pair has to reconnect.
    func unblockUser(_ userID: UUID) async -> String? {
        guard let token = sessionController?.bearerToken else {
            return "Sign in to manage blocked contacts."
        }
        do {
            try await blocksService.unblock(userID: userID, token: token)
        } catch {
            let text = SessionController.userMessage(for: error)
            lastError = text
            return text
        }
        blockedUsers.removeAll { $0.userId == userID }
        lastError = nil
        await refreshBlocks()
        return nil
    }

    // MARK: - Typing / recording
    //
    // Human: The server relays `typing` and `recording` frames to the peer's devices only
    // (routes/ws.rs). These timings are the contract with the web client (`web/src/typing.ts`)
    // — change them together:
    // a sender says `true` when typing starts and again at most every `typingKeepalive` while it
    // goes on, then `false` after `typingIdle` without a keystroke, on send, and on leaving the
    // chat. Recording uses the same keepalive and receiver expiry, but has no idle timeout: it
    // stays on until the sender stops, sends, or leaves. A receiver drops the indicator after
    // `typingExpiry` without a fresh `true`, so a sender that vanishes cannot leave it stuck; a
    // message from that peer clears it at once.

    static let typingKeepalive: TimeInterval = 3
    static let typingIdle: TimeInterval = 3
    static let typingExpiry: TimeInterval = 6

    /// Recording takes precedence over typing when both somehow overlap.
    func peerActivity(for userID: UUID) -> ChatPeerActivity? {
        if recordingPeerIDs.contains(userID) { return .recording }
        if typingPeerIDs.contains(userID) { return .typing }
        return nil
    }

    /// Reports composer activity for `peerUserID`: `isTyping` is false once the draft is empty.
    /// Nothing is sent while typing indicators are off (the server would drop it anyway).
    func setTyping(peerUserID: UUID, isTyping: Bool) {
        guard privacySettings.sendTyping else { return }
        if isTyping { stopRecording() }
        if let sentTo = typingSentTo, sentTo != peerUserID || !isTyping {
            stopTyping()
        }
        guard isTyping else { return }
        typingSentTo = peerUserID
        if typingSentAt.map({ Date().timeIntervalSince($0) >= Self.typingKeepalive }) ?? true {
            realtime.sendTyping(peerUserID: peerUserID, isTyping: true)
            typingSentAt = Date()
        }
        typingIdleTask?.cancel()
        typingIdleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.typingIdle))
            guard !Task.isCancelled else { return }
            self?.stopTyping()
        }
    }

    /// Reports a live voice-note take for `peerUserID`.
    func setRecording(peerUserID: UUID, isRecording: Bool) {
        guard privacySettings.sendTyping else { return }
        if !isRecording {
            if recordingSentTo == peerUserID { stopRecording() }
            return
        }
        if let sentTo = recordingSentTo, sentTo != peerUserID {
            stopRecording()
        }
        stopTyping()
        let already = recordingSentTo == peerUserID
        recordingSentTo = peerUserID
        if !already || recordingSentAt.map({ Date().timeIntervalSince($0) >= Self.typingKeepalive }) ?? true {
            realtime.sendRecording(peerUserID: peerUserID, isRecording: true)
            recordingSentAt = Date()
        }
        recordingKeepaliveTask?.cancel()
        recordingKeepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.typingKeepalive))
                guard !Task.isCancelled else { return }
                guard let self, let peer = self.recordingSentTo else { return }
                self.realtime.sendRecording(peerUserID: peer, isRecording: true)
                self.recordingSentAt = Date()
            }
        }
    }

    /// Says `false` if we last said `true`.
    private func stopTyping() {
        typingIdleTask?.cancel()
        typingIdleTask = nil
        if let peer = typingSentTo {
            realtime.sendTyping(peerUserID: peer, isTyping: false)
        }
        typingSentTo = nil
        typingSentAt = nil
    }

    private func stopRecording() {
        recordingKeepaliveTask?.cancel()
        recordingKeepaliveTask = nil
        if let peer = recordingSentTo {
            realtime.sendRecording(peerUserID: peer, isRecording: false)
        }
        recordingSentTo = nil
        recordingSentAt = nil
    }

    /// A peer started or stopped typing to us; "started" lapses on its own unless refreshed.
    private func setPeerTyping(_ userID: UUID, _ isTyping: Bool) {
        if isTyping, recordingPeerIDs.contains(userID) { setPeerRecording(userID, false) }
        typingExpiryTasks.removeValue(forKey: userID)?.cancel()
        if isTyping {
            if !typingPeerIDs.contains(userID) { typingPeerIDs.insert(userID) }
            typingExpiryTasks[userID] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.typingExpiry))
                guard !Task.isCancelled else { return }
                self?.setPeerTyping(userID, false)
            }
        } else if typingPeerIDs.contains(userID) {
            typingPeerIDs.remove(userID)
        }
    }

    /// A peer started or stopped recording a voice note to us.
    private func setPeerRecording(_ userID: UUID, _ isRecording: Bool) {
        if isRecording, typingPeerIDs.contains(userID) { setPeerTyping(userID, false) }
        recordingExpiryTasks.removeValue(forKey: userID)?.cancel()
        if isRecording {
            if !recordingPeerIDs.contains(userID) { recordingPeerIDs.insert(userID) }
            recordingExpiryTasks[userID] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.typingExpiry))
                guard !Task.isCancelled else { return }
                self?.setPeerRecording(userID, false)
            }
        } else if recordingPeerIDs.contains(userID) {
            recordingPeerIDs.remove(userID)
        }
    }

    private func clearAllTyping() {
        stopTyping()
        stopRecording()
        typingExpiryTasks.values.forEach { $0.cancel() }
        typingExpiryTasks.removeAll()
        typingPeerIDs = []
        recordingExpiryTasks.values.forEach { $0.cancel() }
        recordingExpiryTasks.removeAll()
        recordingPeerIDs = []
    }

    /// Encrypts, uploads, and sends an image message to `peerUserID`.
    ///
    /// At `.original` quality a library file is sent byte-for-byte; nothing is resized or
    /// re-encoded. Optional `caption` is sealed in the media payload (Telegram-style).
    /// Returns a user-facing error string, or `nil` on success.
    func sendImage(
        _ source: MediaImageSource,
        to peerUserID: UUID,
        caption: String = "",
        quality: MediaComposeQuality = .original,
        edits: MediaEdits = MediaEdits(),
        replyTo: MessageReplyReference? = nil
    ) async -> String? {
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayText = trimmedCaption.isEmpty ? "Photo" : trimmedCaption

        let optimisticID = UUID()
        let encoded: EncodedImage
        do {
            let params = quality.encodeParams
            // Keep a full-resolution render + encode off the main actor — it can take a beat
            // on 48 MP files.
            encoded = try await Task.detached(priority: .userInitiated) {
                // Crop, filters, markup and stickers are baked here, at full resolution. An
                // untouched photo skips this entirely and keeps its pass-through.
                var prepared = source
                if !edits.isIdentity {
                    guard let full = MediaCrypto.fullResolutionImage(from: source, maxEdge: params.maxEdge)
                    else { throw MediaCrypto.MediaError.imageEncodeFailed }
                    prepared = .image(MediaEditRenderer.render(full, edits: edits))
                }
                return try MediaCrypto.encode(
                    prepared,
                    maxEdge: params.maxEdge,
                    compression: params.compression,
                    allowsPassthrough: params.allowsPassthrough && edits.isIdentity
                )
            }.value
        } catch {
            return "Could not prepare that photo."
        }

        if NotesIdentity.isNotes(peerUserID) {
            let me = sessionController?.userID ?? Self.notesPeerID
            local.saveSealedMedia(messageID: optimisticID, data: encoded.data)
            let note = ChatMessage(
                id: optimisticID,
                peerUserID: peerUserID,
                senderUserID: me,
                text: displayText,
                createdAt: Date(),
                isMine: true,
                deleted: false,
                receipt: .sent,
                kind: .image,
                imageWidth: encoded.width,
                imageHeight: encoded.height,
                imageData: encoded.data,
                replyTo: replyTo
            )
            var list = threads[peerUserID] ?? []
            list.append(note)
            threads[peerUserID] = list
            persistThread(peerUserID)

            // Multi-device notes photo when online.
            if connectivity.isOnline,
               let token = sessionController?.bearerToken,
               let realMe = sessionController?.userID,
               let material = cryptoController?.material
            {
                notesSync.beginSend(optimisticID: optimisticID)
                do {
                    // Re-key the Notes bubble to the server's id (`NotesSync.adoptSent`):
                    // `finishImageSend` can only swap it in place under the API peer, and this
                    // photo lives under the Notes sentinel.
                    var sent = try await finishImageSend(
                        optimisticID: optimisticID,
                        peerUserID: NotesIdentity.serverPeer(forStoreKey: peerUserID, me: realMe),
                        me: realMe,
                        material: material,
                        token: token,
                        encoded: encoded,
                        caption: trimmedCaption,
                        replyTo: replyTo
                    )
                    if sent.imageData == nil { sent.imageData = encoded.data }
                    await adoptSentNote(sent, optimisticID: optimisticID, conversationID: nil)
                } catch {
                    // Keep local-only photo.
                    notesSync.endSend(optimisticID: optimisticID)
                }
            }
            return nil
        }

        guard let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material
        else { return "Not signed in." }

        let optimistic = ChatMessage(
            id: optimisticID,
            peerUserID: peerUserID,
            senderUserID: me,
            text: displayText,
            createdAt: Date(),
            isMine: true,
            deleted: false,
            receipt: .sending,
            kind: .image,
            imageWidth: encoded.width,
            imageHeight: encoded.height,
            imageData: encoded.data,
            pendingSync: true,
            replyTo: replyTo
        )
        var list = threads[peerUserID] ?? []
        list.append(optimistic)
        threads[peerUserID] = list
        local.saveSealedMedia(messageID: optimisticID, data: encoded.data)
        persistSnapshot()

        if !connectivity.isOnline {
            offlineStatus.networkChanged(hasNetwork: false)
            markImageFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: "Waiting for connection…")
            return nil
        }

        do {
            try await finishImageSend(
                optimisticID: optimisticID,
                peerUserID: peerUserID,
                me: me,
                material: material,
                token: token,
                encoded: encoded,
                caption: trimmedCaption,
                replyTo: replyTo
            )
            lastError = nil
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            markImageFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: message)
            lastError = message
            persistSnapshot()
            return message
        }
    }

    /// Encrypts, uploads, and sends a video message (compressed to fit the media size cap).
    /// Optional `caption` is sealed in the media payload.
    /// Returns a user-facing error string, or `nil` on success.
    /// Sends one composed video: the bubble lands first, then compress → upload → envelope.
    ///
    /// Human: Compression alone can take several seconds on a long 4K clip. Blocking the whole
    /// chat behind a modal spinner for that is exactly what Telegram doesn't do — the bubble
    /// appears immediately with its poster and fills a progress ring in place.
    func sendVideo(
        _ plan: VideoSendPlan,
        to peerUserID: UUID,
        replyTo: MessageReplyReference? = nil
    ) async -> String? {
        let trimmedCaption = plan.caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayText = trimmedCaption.isEmpty ? "Video" : trimmedCaption
        let notes = NotesIdentity.isNotes(peerUserID)

        guard let me = sessionController?.userID ?? (notes ? Self.notesPeerID : nil) else {
            return "Not signed in."
        }
        if !notes, sessionController?.bearerToken == nil || cryptoController?.material == nil {
            return "Not signed in."
        }

        let optimisticID = UUID()
        var list = threads[peerUserID] ?? []
        list.append(
            ChatMessage(
                id: optimisticID,
                peerUserID: peerUserID,
                senderUserID: me,
                text: displayText,
                createdAt: Date(),
                isMine: true,
                deleted: false,
                receipt: .sending,
                kind: .video,
                imageWidth: plan.width,
                imageHeight: plan.height,
                imageData: plan.posterJPEG,
                previewData: plan.posterJPEG,
                mediaByteCount: plan.estimatedBytes,
                voiceDurationMs: plan.durationMs,
                pendingSync: true,
                replyTo: replyTo
            )
        )
        threads[peerUserID] = list
        beginTransfer(
            optimisticID,
            isUpload: true,
            phase: .preparing,
            totalBytes: plan.estimatedBytes
        )

        let encoded: EncodedVideo
        do {
            let onProgress = progressSink(for: optimisticID)
            encoded = try await Task.detached(priority: .userInitiated) {
                try await VideoMedia.encode(
                    sourceURL: plan.sourceURL,
                    trim: plan.trim,
                    removeAudio: plan.removeAudio,
                    quality: plan.quality,
                    onProgress: onProgress
                )
            }.value
        } catch VideoMedia.VideoError.tooLarge {
            let message = plan.quality == .original
                ? "This video is too large to send at original quality. Trim it or choose a lower quality."
                : "This video is too large even after compression. Try a shorter clip."
            markVideoFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: message)
            return message
        } catch {
            let message = "Could not prepare that video."
            markVideoFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: message)
            return message
        }

        // The bubble now has real geometry, duration and poster — no more guessing from the plan.
        applyEncodedVideo(optimisticID: optimisticID, peerUserID: peerUserID, encoded: encoded)
        local.saveSealedMedia(messageID: optimisticID, data: encoded.data)

        if notes {
            if var thread = threads[peerUserID],
               let idx = thread.firstIndex(where: { $0.id == optimisticID })
            {
                thread[idx].receipt = .sent
                thread[idx].pendingSync = false
                threads[peerUserID] = thread
            }
            persistThread(peerUserID)

            if connectivity.isOnline,
               let token = sessionController?.bearerToken,
               let realMe = sessionController?.userID,
               let material = cryptoController?.material
            {
                notesSync.beginSend(optimisticID: optimisticID)
                do {
                    var sent = try await finishVideoSend(
                        optimisticID: optimisticID,
                        peerUserID: NotesIdentity.serverPeer(forStoreKey: peerUserID, me: realMe),
                        me: realMe,
                        material: material,
                        token: token,
                        encoded: encoded,
                        caption: trimmedCaption,
                        replyTo: replyTo
                    )
                    if sent.imageData == nil { sent.imageData = encoded.thumbnailJPEG }
                    if sent.videoData == nil { sent.videoData = encoded.data }
                    if sent.voiceDurationMs == nil { sent.voiceDurationMs = encoded.durationMs }
                    await adoptSentNote(sent, optimisticID: optimisticID, conversationID: nil)
                } catch {
                    // Keep local-only video.
                    notesSync.endSend(optimisticID: optimisticID)
                }
            }
            endTransfer(optimisticID)
            return nil
        }

        guard let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else {
            markVideoFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: "Not signed in.")
            return "Not signed in."
        }

        persistSnapshot()

        if !connectivity.isOnline {
            offlineStatus.networkChanged(hasNetwork: false)
            markVideoFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: "Waiting for connection…")
            return nil
        }

        do {
            try await finishVideoSend(
                optimisticID: optimisticID,
                peerUserID: peerUserID,
                me: me,
                material: material,
                token: token,
                encoded: encoded,
                caption: trimmedCaption,
                trackingTransfer: true,
                replyTo: replyTo
            )
            endTransfer(optimisticID)
            lastError = nil
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            markVideoFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: message)
            lastError = message
            persistSnapshot()
            return message
        }
    }

    /// Folds a finished encode into the optimistic bubble (poster, geometry, bytes).
    private func applyEncodedVideo(
        optimisticID: UUID,
        peerUserID: UUID,
        encoded: EncodedVideo
    ) {
        guard var thread = threads[peerUserID],
              let idx = thread.firstIndex(where: { $0.id == optimisticID })
        else { return }
        thread[idx].imageWidth = encoded.width
        thread[idx].imageHeight = encoded.height
        thread[idx].voiceDurationMs = encoded.durationMs
        thread[idx].videoData = encoded.data
        thread[idx].mediaByteCount = encoded.data.count
        if let thumb = encoded.thumbnailJPEG {
            thread[idx].imageData = thumb
            thread[idx].previewData = thumb
        }
        threads[peerUserID] = thread
    }

    /// Retries a failed outbound video that still has local video data.
    func retryFailedVideo(messageID: UUID, peerUserID: UUID) async -> String? {
        guard let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material,
              var thread = threads[peerUserID],
              let idx = thread.firstIndex(where: { $0.id == messageID && $0.isMine && $0.kind == .video })
        else {
            return "Nothing to retry."
        }

        let data = thread[idx].videoData ?? local.sealedMedia(for: messageID)
        guard let data else { return "Nothing to retry." }

        thread[idx].receipt = .sending
        thread[idx].sendError = nil
        threads[peerUserID] = thread

        let encoded = EncodedVideo(
            data: data,
            width: thread[idx].imageWidth ?? 0,
            height: thread[idx].imageHeight ?? 0,
            durationMs: thread[idx].voiceDurationMs ?? 0,
            mime: "video/mp4",
            thumbnailJPEG: thread[idx].imageData
        )

        let existingCaption = thread[idx].text
        let caption = (existingCaption == "Video" || existingCaption.isEmpty) ? "" : existingCaption
        // The bubble already carries its quote; a retry must re-seal the same one.
        let replyTo = thread[idx].replyTo

        beginTransfer(messageID, isUpload: true, phase: .transferring, totalBytes: data.count)
        do {
            try await finishVideoSend(
                optimisticID: messageID,
                peerUserID: peerUserID,
                me: me,
                material: material,
                token: token,
                encoded: encoded,
                caption: caption,
                trackingTransfer: true,
                replyTo: replyTo
            )
            endTransfer(messageID)
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            markVideoFailed(optimisticID: messageID, peerUserID: peerUserID, error: message)
            return message
        }
    }

    @discardableResult
    private func finishVideoSend(
        optimisticID: UUID,
        peerUserID: UUID,
        me: UUID,
        material: IdentityKeyMaterial,
        token: String,
        encoded: EncodedVideo,
        caption: String,
        trackingTransfer: Bool = false,
        replyTo: MessageReplyReference? = nil
    ) async throws -> ChatMessage {
        let (fileKey, sealedFile) = try MediaCrypto.sealFile(encoded.data)
        if trackingTransfer {
            advanceTransfer(optimisticID, to: .transferring, totalBytes: sealedFile.count)
        }
        let upload = try await mediaService.createUpload(
            sizeBytes: sealedFile.count,
            contentType: "application/octet-stream",
            token: token
        )
        try await mediaService.uploadContent(
            mediaID: upload.mediaObjectId,
            data: sealedFile,
            token: token,
            onProgress: trackingTransfer ? progressSink(for: optimisticID) : nil
        )
        // Envelope sealing + send still have to happen; the ring keeps spinning rather than
        // sitting at 100% while the message quietly finishes.
        if trackingTransfer {
            advanceTransfer(optimisticID, to: .finishing)
        }

        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayText = trimmedCaption.isEmpty ? "Video" : trimmedCaption
        // Shrink the 720px encode poster into an envelope-safe thumb (server 64 KiB CT cap).
        let rawThumb: Data?
        if let thumb = encoded.thumbnailJPEG {
            rawThumb = thumb
        } else {
            rawThumb = await VideoMedia.thumbnailJPEG(from: encoded.data, maxEdge: 320)
        }
        let previewJPEG = rawThumb.flatMap { MediaCrypto.chatPreviewJPEG(from: $0) }
        let peerPub = try await peerIdentityForSending(peerUserID: peerUserID, token: token)
        let (payloadData, sealed, usedPreview) = try Self.sealMediaPayload(
            kind: MediaMessagePayload.kindVideo,
            mime: encoded.mime,
            width: encoded.width,
            height: encoded.height,
            fileKey: fileKey,
            caption: trimmedCaption.isEmpty ? nil : trimmedCaption,
            durationMs: encoded.durationMs,
            previewJPEG: previewJPEG,
            mediaByteCount: encoded.data.count,
            peerUserID: peerUserID,
            peerPub: peerPub,
            material: material,
            me: me,
            replyTo: replyTo
        )
        let dto = try await messagesService.send(
            SendMessageRequest(
                peerUserId: peerUserID,
                clientMessageId: optimisticID,
                contentType: "media",
                ciphertext: sealed.base64EncodedString(),
                mediaObjectId: upload.mediaObjectId
            ),
            token: token
        )
        local.saveSealedMedia(messageID: dto.id, data: encoded.data)
        if dto.id != optimisticID {
            local.removeCaches(messageIDs: [optimisticID])
        }
        let storedBlob = try cacheSentPayload(
            dto: dto,
            uploadedMediaObjectId: upload.mediaObjectId,
            payload: payloadData,
            peerUserID: peerUserID,
            material: material
        )

        let sent = ChatMessage(
            id: dto.id,
            peerUserID: peerUserID,
            senderUserID: me,
            text: displayText,
            createdAt: dto.createdAt,
            createdAtWire: dto.createdAtWire,
            isMine: true,
            deleted: false,
            receipt: receiptStatus(from: dto),
            kind: .video,
            mediaObjectId: storedBlob,
            imageWidth: encoded.width,
            imageHeight: encoded.height,
            imageData: usedPreview,
            previewData: usedPreview,
            mediaByteCount: encoded.data.count,
            videoData: encoded.data,
            voiceDurationMs: encoded.durationMs,
            sendError: nil,
            replyTo: replyTo
        )
        if var thread = threads[peerUserID],
           let idx = thread.firstIndex(where: { $0.id == optimisticID })
        {
            thread[idx] = sent
            threads[peerUserID] = thread
        }
        persistSnapshot()
        await refreshConversations(force: true)
        return sent
    }

    private func markVideoFailed(optimisticID: UUID, peerUserID: UUID, error: String) {
        endTransfer(optimisticID)
        guard var thread = threads[peerUserID],
              let idx = thread.firstIndex(where: { $0.id == optimisticID })
        else { return }
        thread[idx].receipt = .failed
        thread[idx].sendError = error
        thread[idx].pendingSync = true
        threads[peerUserID] = thread
        persistSnapshot()
    }

    // MARK: - Transfer progress

    /// Cancels an in-flight media download (the ring's X). Uploads are not cancellable —
    /// the envelope is already committed to by the time bytes move.
    func cancelMediaDownload(messageID: UUID) {
        guard let task = mediaHydrateTasks[messageID], mediaTransfers[messageID]?.isUpload != true else { return }
        task.cancel()
        mediaHydrateTasks[messageID] = nil
        endTransfer(messageID)
    }

    private func beginTransfer(
        _ messageID: UUID,
        isUpload: Bool,
        phase: MediaTransfer.Phase,
        totalBytes: Int? = nil
    ) {
        mediaTransfers[messageID] = MediaTransfer(
            phase: phase,
            isUpload: isUpload,
            fraction: nil,
            totalBytes: totalBytes
        )
    }

    private func advanceTransfer(
        _ messageID: UUID,
        to phase: MediaTransfer.Phase,
        totalBytes: Int? = nil
    ) {
        guard var transfer = mediaTransfers[messageID] else { return }
        transfer.phase = phase
        transfer.fraction = nil
        if let totalBytes { transfer.totalBytes = totalBytes }
        mediaTransfers[messageID] = transfer
    }

    private func updateTransfer(_ messageID: UUID, fraction: Double) {
        guard var transfer = mediaTransfers[messageID] else { return }
        transfer.fraction = min(1, max(0, fraction))
        mediaTransfers[messageID] = transfer
    }

    private func endTransfer(_ messageID: UUID) {
        mediaTransfers[messageID] = nil
    }

    /// Progress callback safe to hand to the detached encode/transport work.
    ///
    /// The transport calls this off the main actor, so it hops back before touching state.
    private func progressSink(for messageID: UUID) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            guard let controller = self else { return }
            Task { @MainActor in
                controller.updateTransfer(messageID, fraction: fraction)
            }
        }
    }

    /// Loads decrypted full video bytes for a media message (caches on success).
    /// Call only from an explicit download action — never on bubble appear.
    func ensureVideoLoaded(for message: ChatMessage) async {
        guard message.kind == .video,
              message.videoData == nil,
              !message.deleted
        else { return }

        if let existing = mediaHydrateTasks[message.id] {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.hydrateVideo(for: message)
        }
        mediaHydrateTasks[message.id] = task
        await task.value
        if mediaHydrateTasks[message.id] == task {
            mediaHydrateTasks[message.id] = nil
        }
    }

    private func hydrateVideo(for message: ChatMessage) async {
        guard message.kind == .video,
              message.videoData == nil,
              !message.deleted
        else { return }

        if let cached = local.sealedMedia(for: message.id) {
            updateMessageVideo(messageID: message.id, peerID: message.peerUserID, data: cached)
            return
        }

        guard let mediaID = message.mediaObjectId,
              let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else { return }

        beginTransfer(
            message.id,
            isUpload: false,
            phase: .transferring,
            totalBytes: message.mediaByteCount
        )
        defer { endTransfer(message.id) }

        do {
            guard let payloadData = try await mediaPayloadData(for: message, token: token, material: material),
                  let payload = MediaMessagePayload.parse(payloadData), !payload.isFile,
                  let keyData = Data(base64Encoded: payload.k)
            else {
                // Payload missing (e.g. race before first decrypt finished) — retry once via history.
                return
            }

            let sealedFile = try await mediaService.downloadContent(
                mediaID: mediaID,
                token: token,
                limit: .video,
                onProgress: progressSink(for: message.id)
            )
            try Task.checkCancellation()

            // Decrypt + poster are seconds of CPU on a 20 MB clip — the ring keeps spinning.
            advanceTransfer(message.id, to: .finishing)
            let video = try MediaCrypto.openFile(sealed: sealedFile, keyData: keyData)
            guard stillHoldsMedia(message.id, peerID: message.peerUserID) else { return }
            local.saveSealedMedia(messageID: message.id, data: video)

            // Poster frame for the bubble (image path uses jpeg bytes; video needs a still).
            let poster = await VideoMedia.thumbnailJPEG(from: video)
            guard stillHoldsMedia(message.id, peerID: message.peerUserID) else {
                local.removeCaches(messageIDs: [message.id])
                return
            }

            updateMessageVideo(
                messageID: message.id,
                peerID: message.peerUserID,
                data: video,
                durationMs: payload.d,
                width: payload.w > 0 ? payload.w : nil,
                height: payload.h > 0 ? payload.h : nil,
                caption: payload.c,
                posterJPEG: poster
            )
        } catch {
            // Leave placeholder; reopen thread / tap to retry.
        }
    }

    private func updateMessageVideo(
        messageID: UUID,
        peerID: UUID,
        data: Data,
        durationMs: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        caption: String? = nil,
        posterJPEG: Data? = nil
    ) {
        // Prefer the thread key that actually holds this id (ingest can race with peer remap).
        let resolvedPeer: UUID
        if threads[peerID]?.contains(where: { $0.id == messageID }) == true {
            resolvedPeer = peerID
        } else {
            resolvedPeer = self.peerID(forMessage: messageID) ?? peerID
        }

        guard var thread = threads[resolvedPeer],
              let idx = thread.firstIndex(where: { $0.id == messageID }),
              !thread[idx].deleted
        else { return }

        var updated = thread[idx]
        updated.videoData = data
        updated.kind = ChatMessageKind.video
        if let durationMs { updated.voiceDurationMs = durationMs }
        if let width, width > 0 { updated.imageWidth = width }
        if let height, height > 0 { updated.imageHeight = height }
        if let posterJPEG, updated.imageData == nil {
            updated.imageData = posterJPEG
            if let ui = UIImage(data: posterJPEG) {
                DecodedImageCache.store(messageID, image: ui)
            }
        }

        // Caption is normally set at decode; only fill if still the generic placeholder.
        if let caption {
            let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, updated.text == "Video" || updated.text == "Media" {
                // In place: a rebuilt message would lose its reply, preview and reactions.
                updated.text = trimmed
            }
        }

        thread[idx] = updated
        threads[resolvedPeer] = thread
    }

    /// Retries a failed outbound photo that still has local image data.
    func retryFailedImage(messageID: UUID, peerUserID: UUID) async -> String? {
        guard let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material,
              var thread = threads[peerUserID],
              let idx = thread.firstIndex(where: { $0.id == messageID && $0.isMine && $0.kind == .image }),
              let data = thread[idx].imageData
        else {
            return "Nothing to retry."
        }

        thread[idx].receipt = .sending
        thread[idx].sendError = nil
        threads[peerUserID] = thread

        // The bytes were already prepared for the first attempt — re-encoding here would throw
        // away whatever quality the first pass chose and add a second generation of JPEG loss.
        let size = MediaCrypto.pixelSize(for: data)
        let encoded = EncodedImage(
            data: data,
            width: size?.width ?? thread[idx].imageWidth ?? 0,
            height: size?.height ?? thread[idx].imageHeight ?? 0,
            mime: MediaCrypto.mimeType(for: data)
        )

        let existingCaption = thread[idx].text
        let caption = (existingCaption == "Photo" || existingCaption.isEmpty) ? "" : existingCaption
        // The bubble already carries its quote; a retry must re-seal the same one.
        let replyTo = thread[idx].replyTo

        do {
            try await finishImageSend(
                optimisticID: messageID,
                peerUserID: peerUserID,
                me: me,
                material: material,
                token: token,
                encoded: encoded,
                caption: caption,
                replyTo: replyTo
            )
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            markImageFailed(optimisticID: messageID, peerUserID: peerUserID, error: message)
            return message
        }
    }

    /// Returns the delivered message as the server keyed it, so callers whose bubble lives
    /// under a different thread key (Notes) can re-key theirs instead of guessing.
    @discardableResult
    private func finishImageSend(
        optimisticID: UUID,
        peerUserID: UUID,
        me: UUID,
        material: IdentityKeyMaterial,
        token: String,
        encoded: EncodedImage,
        caption: String,
        replyTo: MessageReplyReference? = nil
    ) async throws -> ChatMessage {
        let (fileKey, sealedFile) = try MediaCrypto.sealFile(encoded.data)
        let upload = try await mediaService.createUpload(
            sizeBytes: sealedFile.count,
            contentType: "application/octet-stream",
            token: token
        )
        try await mediaService.uploadContent(
            mediaID: upload.mediaObjectId,
            data: sealedFile,
            token: token
        )

        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayText = trimmedCaption.isEmpty ? "Photo" : trimmedCaption
        let previewJPEG = MediaCrypto.chatPreviewJPEG(from: encoded.data)
        let peerPub = try await peerIdentityForSending(peerUserID: peerUserID, token: token)
        let (payloadData, sealed, usedPreview) = try Self.sealMediaPayload(
            kind: MediaMessagePayload.kindImage,
            mime: encoded.mime,
            width: encoded.width,
            height: encoded.height,
            fileKey: fileKey,
            caption: trimmedCaption.isEmpty ? nil : trimmedCaption,
            durationMs: nil,
            previewJPEG: previewJPEG,
            mediaByteCount: encoded.data.count,
            peerUserID: peerUserID,
            peerPub: peerPub,
            material: material,
            me: me,
            replyTo: replyTo
        )
        let dto = try await messagesService.send(
            SendMessageRequest(
                peerUserId: peerUserID,
                // Idempotency key. Without it the default is a fresh UUID per attempt, so a
                // retried or raced flush inserts a *second* server row for the same photo.
                clientMessageId: optimisticID,
                contentType: "media",
                ciphertext: sealed.base64EncodedString(),
                mediaObjectId: upload.mediaObjectId
            ),
            token: token
        )
        local.saveSealedMedia(messageID: dto.id, data: encoded.data)
        if dto.id != optimisticID {
            local.removeCaches(messageIDs: [optimisticID])
        }
        // Cache the file key of the row the server kept, not this upload when it was a replay.
        let storedBlob = try cacheSentPayload(
            dto: dto,
            uploadedMediaObjectId: upload.mediaObjectId,
            payload: payloadData,
            peerUserID: peerUserID,
            material: material
        )

        let sent = ChatMessage(
            id: dto.id,
            peerUserID: peerUserID,
            senderUserID: me,
            text: displayText,
            createdAt: dto.createdAt,
            createdAtWire: dto.createdAtWire,
            isMine: true,
            deleted: false,
            receipt: receiptStatus(from: dto),
            kind: .image,
            mediaObjectId: storedBlob,
            imageWidth: encoded.width,
            imageHeight: encoded.height,
            imageData: encoded.data,
            previewData: usedPreview,
            mediaByteCount: encoded.data.count,
            sendError: nil,
            replyTo: replyTo
        )
        if var thread = threads[peerUserID],
           let idx = thread.firstIndex(where: { $0.id == optimisticID })
        {
            thread[idx] = sent
            threads[peerUserID] = thread
        }
        persistSnapshot()
        await refreshConversations(force: true)
        return sent
    }

    /// Server hard-cap on decoded message ciphertext (see `MAX_CIPHERTEXT_BYTES` = 64 KiB).
    /// Dual-seal / v3+self roughly doubles payload size — keep sealed envelopes under this.
    private static let maxSealedEnvelopeBytes = 60 * 1024
    /// Payload plaintext budget before sealing (thumb Base64 is the usual offender).
    /// v3 envelopes carry DR + peer identity box + self box, so keep plaintext smaller
    /// than the old dual-seal budget or the server 64 KiB cap rejects the send.
    private static let maxMediaPayloadPlaintextBytes = 12 * 1024

    /// Builds + seals a media envelope, dropping the preview if it would exceed the server CT cap.
    private static func sealMediaPayload(
        kind: String,
        mime: String,
        width: Int,
        height: Int,
        fileKey: Data,
        caption: String?,
        durationMs: Int?,
        previewJPEG: Data?,
        mediaByteCount: Int,
        peerUserID: UUID,
        peerPub: Data,
        material: IdentityKeyMaterial,
        me: UUID,
        replyTo: MessageReplyReference? = nil,
        linkPreview: LinkPreview? = nil
    ) throws -> (payloadData: Data, sealed: Data, usedPreview: Data?) {
        let safePreview: Data? = {
            guard let previewJPEG,
                  previewJPEG.count <= MediaCrypto.maxEnvelopePreviewBytes
            else { return nil }
            return previewJPEG
        }()

        return try sealPayload(
            MediaMessagePayload(
                t: kind,
                mime: mime,
                w: width,
                h: height,
                k: fileKey.base64EncodedString(),
                c: caption,
                d: durationMs,
                th: safePreview?.base64EncodedString(),
                s: mediaByteCount,
                re: replyTo,
                lp: linkPreview
            ),
            peerUserID: peerUserID,
            peerPub: peerPub,
            material: material,
            me: me
        )
    }

    /// Seals a media payload, dropping its preview (`th`) if the envelope would exceed the
    /// server cap.
    private static func sealPayload(
        _ payload: MediaMessagePayload,
        peerUserID: UUID,
        peerPub: Data,
        material: IdentityKeyMaterial,
        me: UUID
    ) throws -> (payloadData: Data, sealed: Data, usedPreview: Data?) {
        let safePreview: Data? = payload.previewJPEG.flatMap { preview in
            preview.count <= MediaCrypto.maxEnvelopePreviewBytes ? preview : nil
        }
        func encode(includePreview: Bool) throws -> Data {
            var copy = payload
            copy.th = includePreview ? safePreview?.base64EncodedString() : nil
            // The recipient, sealed inside (security audit M7): the API peer, me in Notes.
            copy.to = peerUserID
            return try copy.encoded()
        }

        var includePreview = safePreview != nil
        var payloadData = try encode(includePreview: includePreview)
        if includePreview, payloadData.count > maxMediaPayloadPlaintextBytes {
            includePreview = false
            payloadData = try encode(includePreview: false)
        }

        var sealed = try MessageCrypto.seal(
            plaintext: payloadData,
            peerUserID: peerUserID,
            toPeerIdentityPublicKey: peerPub,
            ourPrivateKey: material.agreementPrivateKey,
            ourIdentityPublicKey: material.identityPublicKeyData,
            ourUserID: me
        )
        // Last resort: drop preview and reseal once (advances DR by one unused step — safe).
        if sealed.count > maxSealedEnvelopeBytes, includePreview {
            includePreview = false
            payloadData = try encode(includePreview: false)
            sealed = try MessageCrypto.seal(
                plaintext: payloadData,
                peerUserID: peerUserID,
                toPeerIdentityPublicKey: peerPub,
                ourPrivateKey: material.agreementPrivateKey,
                ourIdentityPublicKey: material.identityPublicKeyData,
                ourUserID: me
            )
        }
        if sealed.count > maxSealedEnvelopeBytes {
            throw APIError.server(
                code: "VALIDATION_ERROR",
                message: "Media message is too large to send. Try a shorter video or smaller photo.",
                statusCode: 400,
                reason: nil
            )
        }
        return (payloadData, sealed, includePreview ? safePreview : nil)
    }

    /// Records are done by the view; this encrypts, uploads, and sends a voice message.
    /// A `transcript` known up front is sealed inside the media payload (never sent as plaintext).
    /// - Parameter transcriptProvider: Produces the on-device transcript. Runs *beside* the send,
    ///   never in front of it: the note goes out as soon as it is sealed and uploaded, so the
    ///   other side can play it right away. The transcript shows here when ready and follows
    ///   as a sealed annotation, so the recipient still gets it without re-transcribing.
    func sendVoice(
        audioData: Data,
        durationMs: Int,
        to peerUserID: UUID,
        waveform: [UInt8]? = nil,
        transcript: String? = nil,
        replyTo: MessageReplyReference? = nil,
        transcriptProvider: ((UUID) async -> String?)? = nil
    ) async -> String? {
        let staged = stageVoice(
            audioData: audioData,
            durationMs: durationMs,
            to: peerUserID,
            waveform: waveform,
            transcript: transcript,
            replyTo: replyTo,
            take: nil,
            createdAt: Date(),
            transcriptProvider: transcriptProvider
        )
        return await deliverVoice(staged)
    }

    /// Sends the notes of one take, oldest first, each as its own voice message
    /// (`docs/voice-takes.md`, "Sending").
    ///
    /// Human: A take is usually one note and then this is `sendVoice`. A take that ran past the
    /// longest note is several: every bubble appears at once, in the order spoken, and the notes
    /// then go out one after the other, so they reach the server in that order. The quote belongs
    /// to the first note only. Each note of such a take carries the take's id, its place and the
    /// count, which is how the other side plays them as one. A note that fails keeps its bubble
    /// for a retry and does not hold back the ones after it.
    /// Agent: WRITES one optimistic message per note, then HTTP per note in order. RETURNS the
    /// first failure's message, or nil.
    func sendVoiceTake(
        _ notes: [VoiceRecorder.Recording],
        to peerUserID: UUID,
        replyTo: MessageReplyReference? = nil,
        transcriptProvider: ((VoiceRecorder.Recording, UUID) async -> String?)? = nil
    ) async -> String? {
        let places = VoiceTakePlace.places(forNotes: notes.count)
        let now = Date()
        let staged = zip(notes, places).enumerated().map { index, pair in
            let (note, place) = pair
            return stageVoice(
                audioData: note.data,
                durationMs: note.durationMs,
                to: peerUserID,
                waveform: note.waveform,
                transcript: nil,
                replyTo: index == 0 ? replyTo : nil,
                take: place,
                // A millisecond apart, so the notes keep their order wherever a thread is
                // sorted by time (the offline queue, Notes).
                createdAt: now.addingTimeInterval(Double(index) / 1000),
                transcriptProvider: transcriptProvider.map { provider in { id in await provider(note, id) } }
            )
        }
        var firstError: String?
        for note in staged {
            let error = await deliverVoice(note)
            if firstError == nil { firstError = error }
        }
        return firstError
    }

    /// A voice note whose bubble is in the thread and which has not gone out yet.
    private struct StagedVoice {
        let optimisticID: UUID
        let peerUserID: UUID
        let audioData: Data
        let durationMs: Int
        let waveform: [UInt8]?
        let transcript: String?
        let displayText: String
        let replyTo: MessageReplyReference?
        let take: VoiceTakePlace?
    }

    /// Puts a voice note's bubble into the thread, keeps its audio and starts its transcript.
    private func stageVoice(
        audioData: Data,
        durationMs: Int,
        to peerUserID: UUID,
        waveform: [UInt8]?,
        transcript: String?,
        replyTo: MessageReplyReference?,
        take: VoiceTakePlace?,
        createdAt: Date,
        transcriptProvider: ((UUID) async -> String?)?
    ) -> StagedVoice {
        let optimisticID = UUID()
        let me = sessionController?.userID ?? Self.notesPeerID

        let optimistic = ChatMessage(
            id: optimisticID,
            peerUserID: peerUserID,
            senderUserID: me,
            text: "Voice message",
            createdAt: createdAt,
            isMine: true,
            deleted: false,
            receipt: .sending,
            kind: .voice,
            voiceData: audioData,
            voiceDurationMs: durationMs,
            voiceWaveform: waveform,
            transcript: nil,
            // Notes too: a voice note recorded in Notes syncs like any other media.
            pendingSync: true,
            replyTo: replyTo,
            voiceTake: take
        )
        var list = threads[peerUserID] ?? []
        list.append(optimistic)
        threads[peerUserID] = list
        local.saveSealedMedia(messageID: optimisticID, data: audioData)

        // Capped so a long note's transcript can never push the sealed message past the
        // server's size limit (which would fail the whole voice message).
        let trimmedTranscript = transcript.map(MessageAnnotation.clampTranscript).flatMap { $0.isEmpty ? nil : $0 }
        let displayText = trimmedTranscript ?? "Voice message"
        if trimmedTranscript == nil, let transcriptProvider {
            // Bubble is visible now; transcribe beside the send rather than in front of it.
            voiceTranscriptsInFlight.insert(optimisticID)
            Task {
                let made = await transcriptProvider(optimisticID)
                    .map(MessageAnnotation.clampTranscript)
                    .flatMap { $0.isEmpty ? nil : $0 }
                await applyOwnVoiceTranscript(made, optimisticID: optimisticID, peerUserID: peerUserID)
            }
        }
        if let trimmedTranscript,
           var thread = threads[peerUserID],
           let idx = thread.firstIndex(where: { $0.id == optimisticID })
        {
            thread[idx].transcript = trimmedTranscript
            threads[peerUserID] = thread
        }

        return StagedVoice(
            optimisticID: optimisticID,
            peerUserID: peerUserID,
            audioData: audioData,
            durationMs: durationMs,
            waveform: waveform,
            transcript: trimmedTranscript,
            displayText: displayText,
            replyTo: replyTo,
            take: take
        )
    }

    /// Seals, uploads and sends a staged voice note; a failure leaves its bubble for a retry.
    ///
    /// Human: In Notes it is sealed to my own identity and sent to the self conversation; the
    /// bubble stays under the Notes key and is re-keyed by `NotesSync.adoptSent`.
    private func deliverVoice(_ staged: StagedVoice) async -> String? {
        let optimisticID = staged.optimisticID
        let peerUserID = staged.peerUserID
        let audioData = staged.audioData
        let durationMs = staged.durationMs
        let waveform = staged.waveform
        let trimmedTranscript = staged.transcript
        let displayText = staged.displayText
        let replyTo = staged.replyTo

        guard let token = sessionController?.bearerToken,
              let material = cryptoController?.material,
              let realMe = sessionController?.userID
        else { return "Not signed in." }

        persistSnapshot()

        if !connectivity.isOnline {
            offlineStatus.networkChanged(hasNetwork: false)
            if var thread = threads[peerUserID],
               let idx = thread.firstIndex(where: { $0.id == optimisticID })
            {
                var updated = thread[idx]
                updated.receipt = .failed
                updated.sendError = "Waiting for connection…"
                updated.pendingSync = true
                // Replace so display text can include the transcript.
                thread[idx] = ChatMessage(
                    id: updated.id,
                    peerUserID: updated.peerUserID,
                    senderUserID: updated.senderUserID,
                    text: displayText,
                    createdAt: updated.createdAt,
                    createdAtWire: updated.createdAtWire,
                    isMine: true,
                    deleted: false,
                    receipt: .failed,
                    kind: .voice,
                    mediaObjectId: updated.mediaObjectId,
                    voiceData: updated.voiceData,
                    voiceDurationMs: updated.voiceDurationMs,
                    voiceWaveform: updated.voiceWaveform,
                    transcript: updated.transcript ?? trimmedTranscript,
                    sendError: "Waiting for connection…",
                    pendingSync: true,
                    replyTo: replyTo,
                    voiceTake: updated.voiceTake
                )
                threads[peerUserID] = thread
            }
            persistSnapshot()
            return nil
        }

        do {
            try await finishVoiceSend(
                optimisticID: optimisticID,
                peerUserID: NotesIdentity.serverPeer(forStoreKey: peerUserID, me: realMe),
                storePeerID: peerUserID,
                me: realMe,
                material: material,
                token: token,
                audioData: audioData,
                durationMs: durationMs,
                waveform: waveform,
                transcript: trimmedTranscript,
                displayText: displayText,
                replyTo: replyTo,
                take: staged.take
            )
            lastError = nil
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            if var thread = threads[peerUserID],
               let idx = thread.firstIndex(where: { $0.id == optimisticID })
            {
                let existing = thread[idx]
                thread[idx] = ChatMessage(
                    id: existing.id,
                    peerUserID: existing.peerUserID,
                    senderUserID: existing.senderUserID,
                    text: displayText,
                    createdAt: existing.createdAt,
                    createdAtWire: existing.createdAtWire,
                    isMine: true,
                    deleted: false,
                    receipt: .failed,
                    kind: .voice,
                    mediaObjectId: existing.mediaObjectId,
                    voiceData: existing.voiceData ?? audioData,
                    voiceDurationMs: existing.voiceDurationMs ?? durationMs,
                    voiceWaveform: existing.voiceWaveform ?? waveform,
                    transcript: existing.transcript ?? trimmedTranscript,
                    sendError: message,
                    pendingSync: true,
                    replyTo: replyTo,
                    voiceTake: existing.voiceTake
                )
                threads[peerUserID] = thread
            }
            lastError = message
            persistSnapshot()
            return message
        }
    }

    /// Keeps a transcript made on this device and shares it with the chat as an annotation, so
    /// the other side — and our other devices, the web client included — show it without
    /// transcribing again.
    ///
    /// Human: Best effort by design. The transcript is already visible here; a failed share only
    /// means the other side can transcribe for themselves. In Notes it goes to the self
    /// conversation, for our other devices. Nothing is shared for a note the server hasn't keyed
    /// yet (its id would mean nothing to the other side), nor for a Notes voice note that only
    /// ever lived on this device.
    func shareTranscript(_ transcript: String, forVoiceMessage messageID: UUID, peerUserID: UUID) async {
        let text = MessageAnnotation.clampTranscript(transcript)
        guard !text.isEmpty,
              var thread = threads[peerUserID],
              let index = thread.firstIndex(where: { $0.id == messageID }),
              thread[index].kind == .voice,
              (thread[index].transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        thread[index].transcript = text
        threads[peerUserID] = thread
        persistThread(peerUserID)
        await sendTranscriptAnnotation(text, forVoiceMessage: messageID, peerUserID: peerUserID)
    }

    /// Shows the transcript of a note we just recorded, and shares it once the note is sent.
    /// `nil` means there is none (no model yet, no speech, or it failed); the note stays as is.
    private func applyOwnVoiceTranscript(_ text: String?, optimisticID: UUID, peerUserID: UUID) async {
        voiceTranscriptsInFlight.remove(optimisticID)
        let messageID = sentVoiceIDs.removeValue(forKey: optimisticID) ?? optimisticID
        guard let text,
              var thread = threads[peerUserID],
              let index = thread.firstIndex(where: { $0.id == messageID }),
              thread[index].kind == .voice,
              !thread[index].deleted
        else { return }
        if (thread[index].transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            thread[index].transcript = text
            threads[peerUserID] = thread
            persistThread(peerUserID)
        }
        let note = thread[index]
        if note.id == optimisticID, note.pendingSync || note.receipt == .sending || note.receipt == .failed {
            // Still on its way (or queued offline); `finishVoiceSend` shares it once keyed.
            transcriptsAwaitingSend[optimisticID] = text
            return
        }
        await sendTranscriptAnnotation(text, forVoiceMessage: note.id, peerUserID: peerUserID)
    }

    /// Seals `text` as a transcript annotation for a sent voice note. Best effort; see
    /// `shareTranscript`.
    ///
    /// - Parameter peerUserID: The thread key (the Notes key in Notes); the annotation is sealed
    ///   to and sent to its server peer (me in Notes).
    /// Agent: A Notes voice note without a server media id was recorded before Notes synced
    /// voice: it stays local, so nothing is sent for it.
    private func sendTranscriptAnnotation(_ text: String, forVoiceMessage messageID: UUID, peerUserID storePeerID: UUID) async {
        guard let note = threads[storePeerID]?.first(where: { $0.id == messageID }),
              !NotesIdentity.isNotes(storePeerID) || note.mediaObjectId != nil,
              !note.deleted,
              !note.pendingSync,
              note.receipt != .sending,
              note.receipt != .failed,
              connectivity.isOnline,
              let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material
        else { return }
        let peerUserID = NotesIdentity.serverPeer(forStoreKey: storePeerID, me: me)

        do {
            // Names its recipient inside (security audit M7).
            let plaintext = try JSONEncoder().encode(MessageAnnotation.transcript(text, for: messageID, to: peerUserID))
            let peerPub = try await peerIdentityForSending(peerUserID: peerUserID, token: token)
            let sealed = try MessageCrypto.seal(
                plaintext: plaintext,
                peerUserID: peerUserID,
                toPeerIdentityPublicKey: peerPub,
                ourPrivateKey: material.agreementPrivateKey,
                ourIdentityPublicKey: material.identityPublicKeyData,
                ourUserID: me
            )
            let dto = try await messagesService.send(
                SendMessageRequest(
                    peerUserId: peerUserID,
                    clientMessageId: UUID(),
                    contentType: MessageAnnotation.contentType,
                    ciphertext: sealed.base64EncodedString()
                ),
                token: token
            )
            // DR is one-shot: our own history decode reads this instead of re-opening.
            local.saveSealedPlaintext(messageID: dto.id, senderUserID: dto.senderUserId, data: plaintext)
        } catch {
            // Kept locally either way; see the Human note on `shareTranscript`.
        }
    }

    /// Seals, uploads and sends a voice note, then swaps its bubble for the sent copy.
    ///
    /// - Parameters:
    ///   - peerUserID: The API peer the note is sealed to and sent to (me in Notes).
    ///   - storePeerID: The thread key holding the bubble when it differs from `peerUserID`
    ///     (the Notes key); nil for a peer chat.
    /// Agent: HTTP media upload + POST /messages; WRITES threads[storePeerID ?? peerUserID].
    /// In Notes the bubble is handed to `adoptSentNote`; one deleted while sending has its
    /// server copy deleted and shares no transcript.
    @discardableResult
    private func finishVoiceSend(
        optimisticID: UUID,
        peerUserID: UUID,
        storePeerID: UUID? = nil,
        me: UUID,
        material: IdentityKeyMaterial,
        token: String,
        audioData: Data,
        durationMs: Int,
        waveform: [UInt8]?,
        transcript: String?,
        displayText: String,
        replyTo: MessageReplyReference? = nil,
        take: VoiceTakePlace?
    ) async throws -> ChatMessage {
        let (fileKey, sealedFile) = try MediaCrypto.sealFile(audioData)
        let upload = try await mediaService.createUpload(
            sizeBytes: sealedFile.count,
            contentType: "application/octet-stream",
            token: token
        )
        try await mediaService.uploadContent(
            mediaID: upload.mediaObjectId,
            data: sealedFile,
            token: token
        )

        var payload = MediaMessagePayload.voiceNote(
            key: fileKey,
            durationMs: durationMs,
            waveform: waveform,
            transcript: transcript,
            replyTo: replyTo,
            take: take,
            to: peerUserID
        )
        var payloadData = try payload.encoded()
        if payloadData.count > Self.maxMediaPayloadPlaintextBytes, payload.c != nil {
            payload.c = nil
            payloadData = try payload.encoded()
        }
        let peerPub = try await peerIdentityForSending(peerUserID: peerUserID, token: token)
        var sealed = try MessageCrypto.seal(
            plaintext: payloadData,
            peerUserID: peerUserID,
            toPeerIdentityPublicKey: peerPub,
            ourPrivateKey: material.agreementPrivateKey,
            ourIdentityPublicKey: material.identityPublicKeyData,
            ourUserID: me
        )
        if sealed.count > Self.maxSealedEnvelopeBytes, payload.c != nil {
            payload.c = nil
            payloadData = try payload.encoded()
            sealed = try MessageCrypto.seal(
                plaintext: payloadData,
                peerUserID: peerUserID,
                toPeerIdentityPublicKey: peerPub,
                ourPrivateKey: material.agreementPrivateKey,
                ourIdentityPublicKey: material.identityPublicKeyData,
                ourUserID: me
            )
        }
        if sealed.count > Self.maxSealedEnvelopeBytes {
            throw APIError.server(
                code: "VALIDATION_ERROR",
                message: "Media message is too large to send. Try a shorter voice note.",
                statusCode: 400,
                reason: nil
            )
        }
        let dto = try await messagesService.send(
            SendMessageRequest(
                peerUserId: peerUserID,
                clientMessageId: optimisticID,
                contentType: "media",
                ciphertext: sealed.base64EncodedString(),
                mediaObjectId: upload.mediaObjectId
            ),
            token: token
        )
        local.saveSealedMedia(messageID: dto.id, data: audioData)
        if dto.id != optimisticID {
            local.removeCaches(messageIDs: [optimisticID])
        }
        let storedBlob = try cacheSentPayload(
            dto: dto,
            uploadedMediaObjectId: upload.mediaObjectId,
            payload: payloadData,
            peerUserID: peerUserID,
            material: material
        )

        let sent = ChatMessage(
            id: dto.id,
            peerUserID: peerUserID,
            senderUserID: me,
            text: displayText,
            createdAt: dto.createdAt,
            createdAtWire: dto.createdAtWire,
            isMine: true,
            deleted: false,
            receipt: receiptStatus(from: dto),
            kind: .voice,
            mediaObjectId: storedBlob,
            voiceData: audioData,
            voiceDurationMs: durationMs,
            voiceWaveform: waveform,
            transcript: transcript,
            replyTo: replyTo,
            voiceTake: take
        )
        let storePeer = storePeerID ?? peerUserID
        if NotesIdentity.isNotes(storePeer) {
            // Notes: `NotesSync` re-keys the bubble (keeping a transcript made meanwhile).
            let kept = threads[storePeer]?.contains { $0.id == optimisticID } == true
            if kept {
                VoiceTranscriptDisclosure.shared.handOff(from: optimisticID, to: dto.id)
                TranscriptionModelInstall.shared.handOff(from: optimisticID, to: dto.id)
            }
            guard await adoptSentNote(sent, optimisticID: optimisticID, conversationID: dto.conversationId) else {
                // Deleted while sending: nothing to annotate or show.
                transcriptsAwaitingSend[optimisticID] = nil
                await refreshConversations(force: true)
                return sent
            }
            if let thread = threads[storePeer] {
                let folded = pendingSharedTranscripts.fold(into: thread, chat: storePeer)
                if folded != thread { threads[storePeer] = folded }
            }
        } else if var thread = threads[peerUserID],
                  let idx = thread.firstIndex(where: { $0.id == optimisticID })
        {
            // Same note, new id: its bubble carries on instead of landing again.
            VoiceTranscriptDisclosure.shared.handOff(from: optimisticID, to: dto.id)
            TranscriptionModelInstall.shared.handOff(from: optimisticID, to: dto.id)
            var replacement = sent
            // A transcript that landed while this was uploading.
            if replacement.transcript == nil { replacement.transcript = thread[idx].transcript }
            thread[idx] = replacement
            threads[peerUserID] = pendingSharedTranscripts.fold(into: thread, chat: peerUserID)
        }
        if voiceTranscriptsInFlight.contains(optimisticID) {
            sentVoiceIDs[optimisticID] = dto.id
        }
        if let late = transcriptsAwaitingSend.removeValue(forKey: optimisticID), payload.c == nil {
            // Sent without it: follow up with the annotation instead.
            Task { await sendTranscriptAnnotation(late, forVoiceMessage: dto.id, peerUserID: storePeer) }
        }
        await refreshConversations(force: true)
        persistSnapshot()
        return sent
    }

    /// Sends a failed voice note again (`VoiceNoteRetry`): the same audio, quote and place in
    /// its take, under the first attempt's client message id.
    ///
    /// Human: A note that is deleted, already sent or on its way does nothing and says nothing,
    /// so a second tap on Retry is harmless.
    /// Agent: READS the thread and the sealed media cache; HTTP via `finishVoiceSend`. RETURNS
    /// nil when sent or when there was nothing to do, else the failure's message.
    func retryFailedVoice(messageID: UUID, peerUserID: UUID) async -> String? {
        guard let attempt = VoiceNoteRetry.attempt(
            for: messageID,
            in: threads[peerUserID] ?? [],
            cachedAudio: { local.sealedMedia(for: $0) }
        ) else { return nil }
        guard let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material
        else { return "Not signed in." }

        if var thread = threads[peerUserID],
           let idx = thread.firstIndex(where: { $0.id == messageID })
        {
            thread[idx].receipt = .sending
            thread[idx].sendError = nil
            threads[peerUserID] = thread
        }
        do {
            try await finishVoiceSend(
                optimisticID: attempt.clientMessageID,
                peerUserID: NotesIdentity.serverPeer(forStoreKey: peerUserID, me: me),
                storePeerID: peerUserID,
                me: me,
                material: material,
                token: token,
                audioData: attempt.audio,
                durationMs: attempt.durationMs,
                waveform: attempt.waveform,
                transcript: attempt.transcript,
                displayText: attempt.displayText,
                replyTo: attempt.replyTo,
                take: attempt.take
            )
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            markVoiceFailed(optimisticID: messageID, peerUserID: peerUserID, error: message)
            return message
        }
    }

    private func markVoiceFailed(optimisticID: UUID, peerUserID: UUID, error: String) {
        guard var thread = threads[peerUserID],
              let idx = thread.firstIndex(where: { $0.id == optimisticID })
        else { return }
        thread[idx].receipt = .failed
        thread[idx].sendError = error
        thread[idx].pendingSync = true
        threads[peerUserID] = thread
        persistSnapshot()
    }

    /// The note that plays after `finishedID` reached its end, with its audio: the next note of
    /// the same take (`VoiceTakeSequence`), and only when its audio is already on this device.
    ///
    /// Human: A note whose audio has not been downloaded does not continue the take, and no
    /// download is started for it: playback stops there (`docs/voice-takes.md`, "Playback").
    /// Agent: READS threads and the local media cache. No network.
    func voiceNoteFollowing(_ finishedID: UUID, in peerUserID: UUID) -> (id: UUID, data: Data)? {
        guard let thread = threads[peerUserID],
              let next = VoiceTakeSequence.next(after: finishedID, in: thread),
              let data = next.voiceData ?? local.sealedMedia(for: next.id)
        else { return nil }
        return (next.id, data)
    }

    /// Loads decrypted voice bytes for playback (deduped; safe to call from many onAppears).
    func ensureVoiceLoaded(for message: ChatMessage) async {
        guard message.kind == .voice,
              message.voiceData == nil,
              !message.deleted
        else { return }

        if let existing = mediaHydrateTasks[message.id] {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.hydrateVoice(for: message)
        }
        mediaHydrateTasks[message.id] = task
        await task.value
        if mediaHydrateTasks[message.id] == task {
            mediaHydrateTasks[message.id] = nil
        }
    }

    private func hydrateVoice(for message: ChatMessage) async {
        guard message.kind == .voice,
              message.voiceData == nil,
              !message.deleted
        else { return }

        if let cached = local.sealedMedia(for: message.id) {
            updateMessageVoice(messageID: message.id, peerID: message.peerUserID, data: cached)
            return
        }

        guard let mediaID = message.mediaObjectId,
              let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else { return }

        do {
            guard let payloadData = try await mediaPayloadData(for: message, token: token, material: material),
                  let payload = MediaMessagePayload.parse(payloadData), !payload.isFile,
                  let keyData = Data(base64Encoded: payload.k)
            else { return }
            let sealedFile = try await mediaService.downloadContent(mediaID: mediaID, token: token, limit: .voice)
            let audio = try MediaCrypto.openFile(sealed: sealedFile, keyData: keyData)
            // Deleted while the file was downloading: do not write it back onto the tombstone.
            guard stillHoldsMedia(message.id, peerID: message.peerUserID) else { return }
            local.saveSealedMedia(messageID: message.id, data: audio)
            updateMessageVoice(
                messageID: message.id,
                peerID: message.peerUserID,
                data: audio,
                durationMs: payload.d,
                transcript: payload.c
            )
        } catch {
            // Leave placeholder; user can retry by reopening.
        }
    }

    private func updateMessageVoice(
        messageID: UUID,
        peerID: UUID,
        data: Data,
        durationMs: Int? = nil,
        transcript: String? = nil
    ) {
        guard var thread = threads[peerID],
              let idx = thread.firstIndex(where: { $0.id == messageID }),
              !thread[idx].deleted
        else { return }
        thread[idx].voiceData = data
        if let durationMs { thread[idx].voiceDurationMs = durationMs }
        if let transcript { thread[idx].transcript = transcript }
        threads[peerID] = thread
    }

    private func markImageFailed(optimisticID: UUID, peerUserID: UUID, error: String) {
        guard var thread = threads[peerUserID],
              let idx = thread.firstIndex(where: { $0.id == optimisticID })
        else { return }
        thread[idx].receipt = .failed
        thread[idx].sendError = error
        thread[idx].pendingSync = true
        threads[peerUserID] = thread
        persistSnapshot()
    }

    /// Loads decrypted full image bytes for a media message (caches on success).
    /// Call only from an explicit download action — never on bubble appear.
    func ensureImageLoaded(for message: ChatMessage) async {
        guard message.kind == .image,
              message.imageData == nil,
              !message.deleted
        else { return }

        if let existing = mediaHydrateTasks[message.id] {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.hydrateImage(for: message)
        }
        mediaHydrateTasks[message.id] = task
        await task.value
        if mediaHydrateTasks[message.id] == task {
            mediaHydrateTasks[message.id] = nil
        }
    }

    private func hydrateImage(for message: ChatMessage) async {
        guard message.kind == .image,
              message.imageData == nil,
              !message.deleted
        else { return }

        if let cached = local.sealedMedia(for: message.id) {
            updateMessageImage(messageID: message.id, peerID: message.peerUserID, data: cached)
            return
        }

        // Notes / offline-only images never have a server media id.
        guard let mediaID = message.mediaObjectId,
              let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else { return }

        beginTransfer(
            message.id,
            isUpload: false,
            phase: .transferring,
            totalBytes: message.mediaByteCount
        )
        defer { endTransfer(message.id) }

        do {
            // Prefer cached media payload (file key). Never re-open as recipient — that
            // advances/desyncs the Double Ratchet after the first successful decrypt.
            guard let payloadData = try await mediaPayloadData(for: message, token: token, material: material),
                  let payload = MediaMessagePayload.parse(payloadData), !payload.isFile,
                  let keyData = Data(base64Encoded: payload.k)
            else { return }

            let sealedFile = try await mediaService.downloadContent(
                mediaID: mediaID,
                token: token,
                limit: .image,
                onProgress: progressSink(for: message.id)
            )
            try Task.checkCancellation()
            advanceTransfer(message.id, to: .finishing)
            let jpeg = try MediaCrypto.openFile(sealed: sealedFile, keyData: keyData)
            guard stillHoldsMedia(message.id, peerID: message.peerUserID) else { return }
            local.saveSealedMedia(messageID: message.id, data: jpeg)
            updateMessageImage(messageID: message.id, peerID: message.peerUserID, data: jpeg)
        } catch {
            // Leave placeholder; user can reopen thread to retry.
        }
    }

    /// Loads the large image of a link preview when its bubble appears.
    ///
    /// Human: Unlike photos (downloaded on tap), preview images load on their own — they are
    /// small, and Telegram auto-downloads them too. The bytes come from Shroud's server and
    /// are decrypted here; the website itself is never contacted by the recipient.
    /// Agent: READS the sealed `t: "link"` payload for the blob key (never re-opens as
    /// recipient); WRITES the JPEG to the sealed media cache and `imageData`.
    func ensureLinkImageLoaded(for message: ChatMessage) async {
        guard message.needsLinkImageDownload else { return }
        if let existing = mediaHydrateTasks[message.id] {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.hydrateLinkImage(for: message)
        }
        mediaHydrateTasks[message.id] = task
        await task.value
        if mediaHydrateTasks[message.id] == task {
            mediaHydrateTasks[message.id] = nil
        }
    }

    private func hydrateLinkImage(for message: ChatMessage) async {
        guard message.needsLinkImageDownload else { return }
        if let cached = local.sealedMedia(for: message.id) {
            updateMessageImage(messageID: message.id, peerID: message.peerUserID, data: cached)
            return
        }
        guard let mediaID = message.mediaObjectId,
              let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else { return }
        do {
            guard let payloadData = try await mediaPayloadData(for: message, token: token, material: material),
                  let payload = MediaMessagePayload.parse(payloadData), !payload.isFile,
                  let keyData = Data(base64Encoded: payload.k)
            else { return }
            let sealedFile = try await mediaService.downloadContent(mediaID: mediaID, token: token, limit: .linkImage)
            try Task.checkCancellation()
            let jpeg = try MediaCrypto.openFile(sealed: sealedFile, keyData: keyData)
            guard stillHoldsMedia(message.id, peerID: message.peerUserID) else { return }
            local.saveSealedMedia(messageID: message.id, data: jpeg)
            updateMessageImage(messageID: message.id, peerID: message.peerUserID, data: jpeg)
        } catch {
            // The block keeps its placeholder; the next appearance tries again.
        }
    }

    // MARK: - Files

    /// Why an opened file can't be handed to a viewer or the share sheet.
    enum FileOpenFailure: Error, Equatable {
        /// The blob isn't on this device (download it first).
        case notDownloaded
        /// The extension isn't in the §4 table.
        case unsupported
        /// The blob failed a check (length, header, a tag). It is dropped, so the next tap
        /// downloads it again.
        case damaged
        /// Anything else: the key is gone, the disk is full, the file system refused. The blob
        /// is kept — nothing says it is wrong.
        case unreadable
    }

    /// A decrypted file under `tmp/shroud-file-{id}/`, until `releaseOpenedFile`.
    struct OpenedFile: Equatable, Sendable {
        let url: URL
        /// The first bytes fit the extension (§4). Only Save and Share may go ahead without it.
        let contentMatches: Bool
    }

    /// Sends one picked file: the bubble lands first, then seal → upload → envelope.
    ///
    /// Human: The file goes out exactly as it is — no compression, metadata kept — sealed into
    /// SHRF1 one 64 KiB segment at a time, so a 2 GB file never sits in memory. The sealed blob
    /// is kept (`LocalFileStore`) and its payload (key, caption, quote) is cached under the
    /// bubble's id, so a failed or offline send retries with the very same bytes.
    /// Agent: Reads the user's original in place (`PickedFile.read`) and closes its scope once it
    /// is sealed; `s` is the size actually sealed, not the one the picker reported. RETURNS a
    /// user-facing error or nil.
    func sendFile(
        _ file: PickedFile,
        to peerUserID: UUID,
        caption: String = "",
        replyTo: MessageReplyReference? = nil
    ) async -> String? {
        defer { file.cleanup() }
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = NotesIdentity.isNotes(peerUserID)

        guard let me = sessionController?.userID ?? (notes ? Self.notesPeerID : nil) else {
            return "Not signed in."
        }
        if !notes, sessionController?.bearerToken == nil || cryptoController?.material == nil {
            return "Not signed in."
        }

        let optimisticID = UUID()
        var list = threads[peerUserID] ?? []
        list.append(
            ChatMessage(
                id: optimisticID,
                peerUserID: peerUserID,
                senderUserID: me,
                text: trimmedCaption,
                createdAt: Date(),
                isMine: true,
                deleted: false,
                receipt: .sending,
                kind: .file,
                previewData: file.audio?.cover?.jpeg,
                mediaByteCount: Int(clamping: file.byteCount),
                voiceDurationMs: file.audio?.durationMs,
                pendingSync: true,
                replyTo: replyTo,
                fileName: file.name,
                fileTitle: file.audio?.title,
                fileArtist: file.audio?.artist
            )
        )
        threads[peerUserID] = list
        beginTransfer(optimisticID, isUpload: true, phase: .preparing, totalBytes: Int(clamping: file.byteCount))

        // Seal and preview off the main actor; the bubble's ring fills with the seal.
        let store = local.fileStore
        let key = FileBlob.makeKey()
        let onProgress = progressSink(for: optimisticID)
        let sealedBytes: Int64
        let preview: FilePreview.Thumbnail?
        do {
            (sealedBytes, preview) = try await Task.detached(priority: .userInitiated) {
                let staging = store.makeStagingURL()
                defer { try? FileManager.default.removeItem(at: staging) }
                // The original is read where it is, under a coordinated read: a file provider
                // downloads it first, so only here is its size known for sure.
                let sealedBytes = try file.read { readable -> Int64 in
                    let size = FileBlob.fileSize(at: readable)
                    let sealedBytes = try FileBlob.seal(from: readable, to: staging, key: key, onProgress: onProgress)
                    // The payload promises `s`; a file that changed while it was read can't keep it.
                    guard sealedBytes == size else { throw FileBlob.BlobError.unreadable }
                    return sealedBytes
                }
                guard sealedBytes > 0, sealedBytes <= SharedFile.maxPlaintextBytes else {
                    throw FileBlob.BlobError.unreadable
                }
                try store.adopt(staging, as: optimisticID)
                // An audio file's cover was read with its tags when it was picked (§11.2).
                if file.type.category == .audio { return (sealedBytes, file.audio?.cover) }
                return (sealedBytes, await FilePreview.thumbnail(for: file))
            }.value
            // Sealed: the picked bytes have done their job.
            file.cleanup()
        } catch {
            file.cleanup()
            store.remove(messageIDs: [optimisticID])
            // The provider couldn't hand the file over (an iCloud file while offline, say).
            let message = (error as? PickedFile.ReadError) == .unavailable
                ? PickedFile.Refusal.unreadable(file.name).message
                : "Could not prepare that file."
            markFileFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: message)
            return message
        }

        let payload = MediaMessagePayload(
            t: MediaMessagePayload.kindFile,
            mime: file.type.mime,
            w: preview?.width ?? 0,
            h: preview?.height ?? 0,
            k: key.withUnsafeBytes { Data($0) }.base64EncodedString(),
            c: trimmedCaption.isEmpty ? nil : trimmedCaption,
            d: file.audio?.durationMs,
            th: preview?.jpeg.base64EncodedString(),
            s: Int(clamping: sealedBytes),
            re: replyTo,
            n: file.name,
            pg: preview?.pageCount,
            ti: file.audio?.title,
            ar: file.audio?.artist
        )
        // Held under the bubble's id until the server keys it: the key, caption and quote a
        // retry or the outbox seal again.
        guard let payloadData = try? payload.encoded() else {
            store.remove(messageIDs: [optimisticID])
            markFileFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: "Could not prepare that file.")
            return "Could not prepare that file."
        }
        local.saveSealedPlaintext(messageID: optimisticID, senderUserID: me, data: payloadData)
        if var thread = threads[peerUserID], let idx = thread.firstIndex(where: { $0.id == optimisticID }) {
            thread[idx].fileStored = true
            thread[idx].mediaByteCount = Int(clamping: sealedBytes)
            thread[idx].previewData = preview?.jpeg
            thread[idx].imageWidth = preview?.width
            thread[idx].imageHeight = preview?.height
            thread[idx].filePageCount = preview?.pageCount
            threads[peerUserID] = thread
        }

        if notes {
            if var thread = threads[peerUserID], let idx = thread.firstIndex(where: { $0.id == optimisticID }) {
                thread[idx].receipt = .sent
                thread[idx].pendingSync = false
                threads[peerUserID] = thread
            }
            persistThread(peerUserID)
            if connectivity.isOnline,
               let token = sessionController?.bearerToken,
               let realMe = sessionController?.userID,
               let material = cryptoController?.material
            {
                notesSync.beginSend(optimisticID: optimisticID)
                do {
                    // Re-key the note to the server's id (`NotesSync.adoptSent`).
                    let sent = try await finishFileSend(
                        optimisticID: optimisticID,
                        peerUserID: NotesIdentity.serverPeer(forStoreKey: peerUserID, me: realMe),
                        me: realMe,
                        material: material,
                        token: token
                    )
                    await adoptSentNote(sent, optimisticID: optimisticID, conversationID: nil)
                } catch {
                    // Keep the local-only file.
                    notesSync.endSend(optimisticID: optimisticID)
                }
            }
            endTransfer(optimisticID)
            return nil
        }

        guard let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else {
            markFileFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: "Not signed in.")
            return "Not signed in."
        }

        persistSnapshot()

        if !connectivity.isOnline {
            offlineStatus.networkChanged(hasNetwork: false)
            markFileFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: "Waiting for connection…")
            return nil
        }

        do {
            try await finishFileSend(
                optimisticID: optimisticID,
                peerUserID: peerUserID,
                me: me,
                material: material,
                token: token,
                trackingTransfer: true
            )
            endTransfer(optimisticID)
            lastError = nil
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            markFileFailed(optimisticID: optimisticID, peerUserID: peerUserID, error: message)
            lastError = message
            persistSnapshot()
            return message
        }
    }

    /// Retries a failed outbound file with the sealed blob and payload it already has.
    func retryFailedFile(messageID: UUID, peerUserID: UUID) async -> String? {
        guard let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material,
              var thread = threads[peerUserID],
              let idx = thread.firstIndex(where: { $0.id == messageID && $0.isMine && $0.kind == .file }),
              local.hasFileBlob(messageID)
        else {
            return "Nothing to retry."
        }
        thread[idx].receipt = .sending
        thread[idx].sendError = nil
        threads[peerUserID] = thread

        beginTransfer(messageID, isUpload: true, phase: .transferring, totalBytes: thread[idx].mediaByteCount)
        do {
            try await finishFileSend(
                optimisticID: messageID,
                peerUserID: peerUserID,
                me: me,
                material: material,
                token: token,
                trackingTransfer: true
            )
            endTransfer(messageID)
            return nil
        } catch {
            let message = SessionController.userMessage(for: error)
            markFileFailed(optimisticID: messageID, peerUserID: peerUserID, error: message)
            return message
        }
    }

    /// Uploads the stored blob, seals its payload into the envelope and sends it.
    ///
    /// Agent: READS the blob at `LocalFileStore.url(for: optimisticID)` and the payload cached
    /// under `optimisticID`; never re-seals the file (same key, same bytes on every attempt).
    /// WRITES the blob and the payload under the server's id.
    @discardableResult
    private func finishFileSend(
        optimisticID: UUID,
        peerUserID: UUID,
        me: UUID,
        material: IdentityKeyMaterial,
        token: String,
        trackingTransfer: Bool = false
    ) async throws -> ChatMessage {
        let sender = threads.values.lazy.flatMap { $0 }.first(where: { $0.id == optimisticID })?.senderUserID ?? me
        guard local.hasFileBlob(optimisticID),
              let cached = local.sealedPlaintext(for: optimisticID, senderUserID: sender)
                ?? local.sealedPlaintext(for: optimisticID, senderUserID: me),
              let payload = MediaMessagePayload.parse(cached), payload.isFile,
              let size = payload.s, size > 0
        else {
            throw APIError.server(code: "VALIDATION_ERROR", message: "This file is no longer on this device.", statusCode: 400, reason: nil)
        }

        let blobURL = local.fileStore.url(for: optimisticID)
        if trackingTransfer {
            advanceTransfer(optimisticID, to: .transferring, totalBytes: size)
        }
        let upload = try await mediaService.createUpload(
            sizeBytes: Int(FileBlob.sealedSize(Int64(size))),
            contentType: "application/octet-stream",
            token: token
        )
        try await mediaService.uploadContent(
            mediaID: upload.mediaObjectId,
            fileURL: blobURL,
            token: token,
            onProgress: trackingTransfer ? progressSink(for: optimisticID) : nil
        )
        if trackingTransfer {
            advanceTransfer(optimisticID, to: .finishing)
        }

        let peerPub = try await peerIdentityForSending(peerUserID: peerUserID, token: token)
        let (payloadData, sealed, usedPreview) = try Self.sealPayload(
            payload,
            peerUserID: peerUserID,
            peerPub: peerPub,
            material: material,
            me: me
        )
        let dto = try await messagesService.send(
            SendMessageRequest(
                peerUserId: peerUserID,
                clientMessageId: optimisticID,
                contentType: "media",
                ciphertext: sealed.base64EncodedString(),
                mediaObjectId: upload.mediaObjectId
            ),
            token: token
        )
        local.fileStore.rekey(from: optimisticID, to: dto.id)
        if dto.id != optimisticID {
            local.removeCaches(messageIDs: [optimisticID])
        }
        let storedBlob = try cacheSentPayload(
            dto: dto,
            uploadedMediaObjectId: upload.mediaObjectId,
            payload: payloadData,
            peerUserID: peerUserID,
            material: material
        )

        let caption = payload.c?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sent = ChatMessage(
            id: dto.id,
            peerUserID: peerUserID,
            senderUserID: me,
            text: caption,
            createdAt: dto.createdAt,
            createdAtWire: dto.createdAtWire,
            isMine: true,
            deleted: false,
            receipt: receiptStatus(from: dto),
            kind: .file,
            mediaObjectId: storedBlob,
            imageWidth: payload.w > 0 ? payload.w : nil,
            imageHeight: payload.h > 0 ? payload.h : nil,
            previewData: usedPreview,
            mediaByteCount: size,
            voiceDurationMs: payload.audioDurationMs,
            sendError: nil,
            replyTo: payload.re,
            fileName: SharedFile.cleanName(payload.n ?? ""),
            fileStored: local.hasFileBlob(dto.id),
            filePageCount: payload.pg,
            fileTitle: AudioFileText.cleanTag(payload.ti),
            fileArtist: AudioFileText.cleanTag(payload.ar)
        )
        if var thread = threads[peerUserID],
           let idx = thread.firstIndex(where: { $0.id == optimisticID })
        {
            thread[idx] = sent
            threads[peerUserID] = thread
        }
        persistSnapshot()
        await refreshConversations(force: true)
        return sent
    }

    private func markFileFailed(optimisticID: UUID, peerUserID: UUID, error: String) {
        endTransfer(optimisticID)
        guard var thread = threads[peerUserID],
              let idx = thread.firstIndex(where: { $0.id == optimisticID })
        else { return }
        thread[idx].receipt = .failed
        thread[idx].sendError = error
        thread[idx].pendingSync = true
        threads[peerUserID] = thread
        persistSnapshot()
    }

    /// Downloads a file's SHRF1 blob into `LocalFileStore` (never decrypted here).
    /// Call only from an explicit tap — never on bubble appear.
    func ensureFileLoaded(for message: ChatMessage) async {
        guard message.needsMediaDownload, message.kind == .file else { return }
        if let existing = mediaHydrateTasks[message.id] {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.hydrateFile(for: message)
        }
        mediaHydrateTasks[message.id] = task
        await task.value
        if mediaHydrateTasks[message.id] == task {
            mediaHydrateTasks[message.id] = nil
        }
    }

    private func hydrateFile(for message: ChatMessage) async {
        guard message.needsMediaDownload,
              let mediaID = message.mediaObjectId,
              let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else { return }

        beginTransfer(message.id, isUpload: false, phase: .transferring, totalBytes: message.mediaByteCount)
        defer { endTransfer(message.id) }

        do {
            guard let payloadData = try await mediaPayloadData(for: message, token: token, material: material),
                  let payload = MediaMessagePayload.parse(payloadData), payload.isFile,
                  let size = payload.s, size > 0
            else { return }

            let download = try await mediaService.downloadContentToFile(
                mediaID: mediaID,
                token: token,
                onProgress: progressSink(for: message.id)
            )
            defer { try? FileManager.default.removeItem(at: download) }
            try Task.checkCancellation()

            // Length and header now; every tag when it is opened, before any byte is shown.
            let length = FileBlob.fileSize(at: download)
            guard length == FileBlob.sealedSize(Int64(size)), FileBlob.hasValidHeader(at: download) else { return }
            guard stillHoldsMedia(message.id, peerID: message.peerUserID) else { return }
            try local.fileStore.adopt(download, as: message.id)
            updateMessageFile(messageID: message.id, peerID: message.peerUserID, stored: true)
        } catch {
            // Leave the bubble on its download arrow; the host says it failed.
        }
    }

    private func updateMessageFile(messageID: UUID, peerID: UUID, stored: Bool) {
        let resolved = threads[peerID]?.contains(where: { $0.id == messageID }) == true
            ? peerID
            : (self.peerID(forMessage: messageID) ?? peerID)
        guard var thread = threads[resolved],
              let idx = thread.firstIndex(where: { $0.id == messageID }),
              !thread[idx].deleted
        else { return }
        thread[idx].fileStored = stored
        threads[resolved] = thread
    }

    /// Decrypts a stored file into `tmp/shroud-file-{id}/{name}` for Quick Look or the share
    /// sheet, segment by segment, and checks its first bytes against its extension (§4).
    ///
    /// Human: The plaintext is written under a hidden staging name and only takes the file's
    /// name after the last tag checked, so a tampered or truncated blob never reaches a viewer.
    /// The bubble's ring spins while a large file decrypts.
    /// Agent: The caller hands the URL on and calls `releaseOpenedFile` when the viewer or the
    /// sheet closes.
    func openFile(_ message: ChatMessage) async -> Result<OpenedFile, FileOpenFailure> {
        guard message.kind == .file, !message.deleted, let type = message.fileType, let name = message.fileName else {
            return .failure(.unsupported)
        }
        guard local.hasFileBlob(message.id) else { return .failure(.notDownloaded) }

        var payloadData = local.sealedPlaintext(for: message.id, senderUserID: message.senderUserID)
        if payloadData.flatMap(MediaMessagePayload.parse)?.isFile != true,
           let token = sessionController?.bearerToken,
           let material = cryptoController?.material
        {
            payloadData = try? await mediaPayloadData(for: message, token: token, material: material)
        }
        guard let payloadData,
              let payload = MediaMessagePayload.parse(payloadData), payload.isFile,
              let keyData = Data(base64Encoded: payload.k), keyData.count == 32,
              let size = payload.s, size > 0
        else { return .failure(.unreadable) }

        beginTransfer(message.id, isUpload: false, phase: .finishing, totalBytes: size)
        defer { endTransfer(message.id) }

        let blob = local.fileStore.url(for: message.id)
        let messageID = message.id
        let result: Result<OpenedFile, FileOpenFailure> = await Task.detached(priority: .userInitiated) {
            do {
                let opened = try FileOpenStaging.open(
                    blob: blob,
                    key: SymmetricKey(data: keyData),
                    plaintextSize: Int64(size),
                    messageID: messageID,
                    name: name,
                    type: type
                )
                return .success(OpenedFile(url: opened.url, contentMatches: opened.contentMatches))
            } catch {
                return .failure(FileOpenStaging.isDamage(error) ? .damaged : .unreadable)
            }
        }.value

        if case .failure(.damaged) = result {
            // A blob that fails its checks is no use kept: the next tap downloads it again
            // (our own unsent file has nothing to download, so it stays for the retry).
            if !message.isMine || message.mediaObjectId != nil {
                local.fileStore.remove(messageIDs: [message.id])
                updateMessageFile(messageID: message.id, peerID: message.peerUserID, stored: false)
            }
        }
        return result
    }

    /// Why a stored audio file can't be handed to the player.
    enum AudioPrepareFailure: Error, Equatable {
        case notDownloaded
        case unsupported
        /// The first bytes don't fit the extension (§4): the player never gets it.
        case contentMismatch(SharedFile.FileType)
        /// The blob failed a check; it is dropped, so the next tap downloads it again.
        case damaged
        case unreadable
    }

    /// The player's `Source` for a stored audio file (`docs/file-sharing.md` §11.5).
    ///
    /// Human: The first play of a message in a session checks the whole blob first — every
    /// tag, the last flag, the length — and its first bytes against the extension, so the
    /// player only ever streams a blob that is known whole. The bubble's ring spins meanwhile.
    /// Later plays skip the check (`AudioFilePlayer.isVerified`).
    /// Agent: Never decrypts to disk; the check reads the blob once off the main actor.
    func audioSource(for message: ChatMessage) async -> Result<AudioFilePlayer.Source, AudioPrepareFailure> {
        guard message.kind == .file, !message.deleted, message.isAudioFile,
              let type = message.fileType, let name = message.fileName
        else { return .failure(.unsupported) }
        guard local.hasFileBlob(message.id) else { return .failure(.notDownloaded) }

        var payloadData = local.sealedPlaintext(for: message.id, senderUserID: message.senderUserID)
        if payloadData.flatMap(MediaMessagePayload.parse)?.isFile != true,
           let token = sessionController?.bearerToken,
           let material = cryptoController?.material
        {
            payloadData = try? await mediaPayloadData(for: message, token: token, material: material)
        }
        guard let payloadData,
              let payload = MediaMessagePayload.parse(payloadData), payload.isFile,
              let keyData = Data(base64Encoded: payload.k), keyData.count == 32,
              let size = payload.s, size > 0
        else { return .failure(.unreadable) }

        let key = SymmetricKey(data: keyData)
        let blob = local.fileStore.url(for: message.id)
        let player = AudioFilePlayer.shared
        if !player.isVerified(message.id) {
            beginTransfer(message.id, isUpload: false, phase: .finishing, totalBytes: size)
            let checked: Result<Data, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    try FileBlob.verify(at: blob, key: key, plaintextSize: Int64(size), prefixBytes: SharedFile.contentCheckBytes)
                }
            }.value
            endTransfer(message.id)
            switch checked {
            case let .success(prefix):
                guard SharedFile.contentMatches(type, header: prefix) else { return .failure(.contentMismatch(type)) }
                player.markVerified(message.id)
            case let .failure(error):
                guard FileOpenStaging.isDamage(error) else { return .failure(.unreadable) }
                // As `openFile`: a blob that fails its checks is downloaded again on the next tap.
                if !message.isMine || message.mediaObjectId != nil {
                    local.fileStore.remove(messageIDs: [message.id])
                    player.forget([message.id])
                    updateMessageFile(messageID: message.id, peerID: message.peerUserID, stored: false)
                }
                return .failure(.damaged)
            }
        }
        return .success(AudioFilePlayer.Source(
            messageID: message.id,
            peerUserID: message.peerUserID,
            blob: blob,
            key: key,
            plaintextSize: Int64(size),
            ext: type.ext,
            title: message.fileTitle ?? name,
            artist: message.fileArtist,
            durationMs: message.voiceDurationMs
        ))
    }

    /// Removes an opened file's plaintext once Quick Look, the PDF viewer or the share sheet
    /// is done with it.
    func releaseOpenedFile(messageID: UUID) {
        FileOpenStaging.remove(for: messageID)
    }

    /// Draws a stored PDF's preview card from the file itself (`docs/file-sharing.md` §10.1),
    /// `pixelWidth` px wide, into `PDFCardPreviewStore`.
    ///
    /// Human: The blob is opened into memory only — never to disk — and only for files up to
    /// 64 MB; the plaintext is gone as soon as page 1 is drawn. Only the payload cache is
    /// asked for the key: a card is never worth a network round trip.
    func requestPDFCard(for message: ChatMessage, pixelWidth: Int) {
        guard message.kind == .file, !message.deleted, message.fileStored,
              message.fileType?.category == .pdf,
              let size = message.mediaByteCount, size > 0, size <= PDFPagePreview.localRenderMaxBytes,
              PDFCardPreviewStore.shared.needsRender(message.id, pixelWidth: pixelWidth),
              let payloadData = local.sealedPlaintext(for: message.id, senderUserID: message.senderUserID),
              let payload = MediaMessagePayload.parse(payloadData), payload.isFile,
              let keyData = Data(base64Encoded: payload.k), keyData.count == 32,
              payload.s == size
        else { return }
        let blob = local.fileStore.url(for: message.id)
        PDFCardPreviewStore.shared.render(message.id, pixelWidth: pixelWidth) {
            await Task.detached(priority: .utility) {
                guard let data = try? FileBlob.openIntoMemory(
                    from: blob,
                    key: SymmetricKey(data: keyData),
                    plaintextSize: Int64(size)
                ),
                    let card = PDFPagePreview.card(from: data, pixelWidth: pixelWidth)
                else { return nil }
                return PDFCardPreviewStore.Card(image: card.image, pageCount: card.pageCount, pixelWidth: pixelWidth)
            }.value
        }
    }

    /// Caches the payload of the row the server kept and returns that row's blob id.
    ///
    /// A retried `client_message_id` is an idempotent replay: the response is the first
    /// attempt's message, whose blob and file key are not this attempt's upload.
    private func cacheSentPayload(
        dto: MessageDTO,
        uploadedMediaObjectId: UUID,
        payload: Data,
        peerUserID: UUID,
        material: IdentityKeyMaterial
    ) throws -> UUID {
        let decision = try SentMediaReplay.decide(
            serverMediaObjectId: dto.mediaObjectId,
            uploadedMediaObjectId: uploadedMediaObjectId,
            thisAttemptPayload: payload,
            serverCiphertextBase64: dto.ciphertext
        ) { envelope in
            let kept = try MessageCrypto.open(
                envelopeData: envelope,
                peerUserID: peerUserID,
                with: material.agreementPrivateKey,
                ourIdentityPublicKey: material.identityPublicKeyData,
                senderIdentityPublicKey: material.identityPublicKeyData,
                as: .sender
            )
            // The kept row must be this chat's: one naming another recipient is not cached
            // (security audit M7).
            guard SealedRecipient.accepts(kept, contentType: "media", expected: peerUserID) else {
                throw SealedRecipient.Misaddressed()
            }
            return kept
        }
        if let kept = decision.payload {
            local.saveSealedPlaintext(messageID: dto.id, senderUserID: dto.senderUserId, data: kept)
        }
        return decision.mediaObjectId
    }

    /// Resolves the sealed media payload JSON (contains AES file key). Never re-opens as recipient
    /// (that would desync Double Ratchet). Inbound must have been cached on first decrypt.
    private func mediaPayloadData(
        for message: ChatMessage,
        token: String,
        material: IdentityKeyMaterial
    ) async throws -> Data? {
        // The payload must name this chat's recipient, if it names one (security audit M7): the
        // chat's peer for mine (me in Notes), me for theirs. One for someone else is never used.
        let me = material.userID
        let recipient = message.isMine
            ? (message.peerUserID == Self.notesPeerID ? me : message.peerUserID)
            : me
        func addressed(_ payload: Data) -> Bool {
            SealedRecipient.accepts(payload, contentType: "media", expected: recipient)
        }
        if let cached = local.sealedPlaintext(for: message.id, senderUserID: message.senderUserID),
           MessageDecoder.isMediaPayloadData(cached)
        {
            return addressed(cached) ? cached : nil
        }
        // Cached text might be the display label if something wrote the wrong blob — ignore it.
        if message.isMine {
            let response = try await messagesService.listMessages(
                peerUserID: message.peerUserID,
                token: token,
                limit: 50
            )
            guard let dto = response.messages.first(where: { $0.id == message.id }),
                  let ciphertextB64 = dto.ciphertext,
                  let envelopeData = Data(base64Encoded: ciphertextB64)
            else { return nil }
            let payloadData = try MessageCrypto.open(
                envelopeData: envelopeData,
                peerUserID: message.peerUserID,
                with: material.agreementPrivateKey,
                ourIdentityPublicKey: material.identityPublicKeyData,
                senderIdentityPublicKey: material.identityPublicKeyData,
                as: .sender
            )
            if MessageDecoder.isMediaPayloadData(payloadData), addressed(payloadData) {
                local.saveSealedPlaintext(messageID: message.id, senderUserID: message.senderUserID, data: payloadData)
                return payloadData
            }
            return nil
        }

        // Inbound recovery: if the thread was reloaded before the first open saved the payload,
        // re-decode this single DTO (open as recipient once) so hydrate can finish.
        let response = try await messagesService.listMessages(
            peerUserID: message.peerUserID,
            token: token,
            limit: 80
        )
        // Only the chat's peer: a message the server lists here under anyone else's name is
        // never opened, nor their key fetched (security audit M7).
        guard let dto = response.messages.first(where: { $0.id == message.id }),
              dto.senderUserId == message.peerUserID,
              dto.senderUserId == message.senderUserID,
              let ciphertextB64 = dto.ciphertext,
              let envelopeData = Data(base64Encoded: ciphertextB64)
        else { return nil }

        // Prefer already-cached open from a concurrent decode of the same message.
        if let cached = local.sealedPlaintext(for: message.id, senderUserID: message.senderUserID),
           MessageDecoder.isMediaPayloadData(cached)
        {
            return addressed(cached) ? cached : nil
        }

        let senderPub = try await resolvePeerIdentityPublicKey(
            peerUserID: dto.senderUserId,
            token: token
        )
        // Only open if we have no sealed plaintext at all — otherwise a bad non-JSON blob
        // would burn a second open. Skip if *any* sealed bytes exist.
        if local.sealedPlaintext(for: message.id, senderUserID: message.senderUserID) != nil {
            return nil
        }
        let payloadData = try MessageCrypto.open(
            envelopeData: envelopeData,
            peerUserID: dto.senderUserId,
            with: material.agreementPrivateKey,
            ourIdentityPublicKey: material.identityPublicKeyData,
            senderIdentityPublicKey: senderPub,
            as: .recipient
        )
        guard MessageDecoder.isMediaPayloadData(payloadData), addressed(payloadData) else { return nil }
        local.saveSealedPlaintext(messageID: message.id, senderUserID: message.senderUserID, data: payloadData)
        return payloadData
    }

    private func updateMessageImage(messageID: UUID, peerID: UUID, data: Data) {
        guard var thread = threads[peerID],
              let idx = thread.firstIndex(where: { $0.id == messageID }),
              !thread[idx].deleted
        else { return }
        thread[idx].imageData = data
        threads[peerID] = thread
    }

    /// False once delete-for-everyone has replaced the message. A download still in flight
    /// must not save the bytes or attach them to the tombstone.
    private func stillHoldsMedia(_ id: UUID, peerID: UUID) -> Bool {
        let resolved = threads[peerID]?.contains(where: { $0.id == id }) == true
            ? peerID
            : (self.peerID(forMessage: id) ?? peerID)
        guard let message = threads[resolved]?.first(where: { $0.id == id }) else { return false }
        return !message.deleted
    }

    func preview(for conversation: ConversationItemDTO) -> String {
        preview(forPeer: conversation.peer.id)
    }

    /// List subtitle for a peer thread (including Notes).
    func preview(forPeer peerID: UUID) -> String {
        ChatListFormatting.preview(
            forPeer: peerID,
            threads: threads,
            isNotes: NotesIdentity.isNotes(peerID)
        )
    }

    /// Latest activity timestamp for Notes (or nil when empty).
    func notesLastActivity() -> Date? {
        threads[Self.notesPeerID]?.last?.createdAt
    }

    /// Relative day label for list rows (Today → time, Yesterday, else date).
    func timeLabel(for date: Date?) -> String {
        ChatListFormatting.timeLabel(for: date)
    }

    /// Clock time for in-bubble meta (always `11:05`-style).
    func clockTimeLabel(for date: Date?) -> String {
        ChatListFormatting.clockTimeLabel(for: date)
    }

    // MARK: - Private

    private func handleRealtime(_ event: RealtimeEvent) {
        switch event {
        case let .messageNew(dto):
            Task { await ingestIncoming(dto) }
        case let .raw(type, json):
            if type == "message.new" {
                Task {
                    await refreshConversations()
                    if let peer = activePeerID {
                        await loadThread(peerUserID: peer)
                    }
                }
            } else if type == "message.delivered" {
                handleDeliveredEvent(json)
            } else if type == "message.read" {
                handleReadEvent(json)
            } else if type == "message.deleted" {
                handleDeletedEvent(json)
            } else if type == "message.reaction" {
                handleReactionEvent(json)
            } else if type == "reactions.seen" {
                handleReactionsSeenEvent(json)
            } else if type == "conversation.deleted" {
                handleConversationDeletedEvent(json)
            } else if type == "conversation.read" {
                handleConversationReadEvent(json)
            } else if type == "conversation.mute" {
                handleConversationMuteEvent(json)
            } else if type == "typing" {
                handleTyping(json)
            } else if type == "recording" {
                handleRecording(json)
            } else if type == "presence.update" {
                handlePresence(json)
            } else if type.hasPrefix("contact.") {
                handleContactRealtime(type: type, json: json)
            }
        }
    }

    /// Apply contact invite / accept / cancel immediately, then refresh from API.
    private func handleContactRealtime(type: String, json: [String: Any]) {
        if type == "contact.request",
           let requestJSON = json["request"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: requestJSON),
           let request = try? JSONDecoder.api.decode(ContactRequestDTO.self, from: data),
           let me = sessionController?.userID,
           request.toUserId == me,
           request.status == "pending"
        {
            // Optimistic insert so Pending shows before the network round-trip.
            if !incomingRequests.contains(where: { $0.id == request.id }) {
                incomingRequests.insert(request, at: 0)
                NotificationsController.shared.announce(
                    kind: .contactRequest,
                    peerUserID: request.fromUserId,
                    username: request.user?.username,
                    conversationID: nil,
                    text: nil,
                    muted: false
                )
            }
        }
        Task { await refreshContacts() }
    }

    private func handleDeliveredEvent(_ json: [String: Any]) {
        guard let idString = json["message_id"] as? String,
              let messageID = UUID(uuidString: idString)
        else { return }
        updateReceipt(messageID: messageID, atLeast: .delivered)
    }

    /// Peer (or one of our other devices) deleted for everyone — tombstone it here too.
    ///
    /// Human: A note deleted on another device of mine (scope `me`) goes from Notes outright,
    /// with no tombstone and no refresh; one this device never had changes nothing.
    /// Agent: CALLS notesIngest.routeDeleted first, then notesSync.removeRemotely.
    private func handleDeletedEvent(_ json: [String: Any]) {
        if case let .removed(noteID) = notesIngest.routeDeleted(json) {
            notesSync.removeRemotely(messageID: noteID)
            return
        }
        guard let idString = json["message_id"] as? String,
              let messageID = UUID(uuidString: idString),
              let peer = peerID(forMessage: messageID)
        else { return }
        tombstoneMessage(messageID: messageID, peerUserID: peer)
        Task { await refreshConversations(force: true) }
    }

    /// A whole chat was deleted — by the peer, or by one of our own other devices.
    ///
    /// Human: Three cases. Our other device deleted it → drop it here too. The peer deleted
    /// it and we had consented → drop it here too. The peer deleted it and we had not →
    /// keep our own messages and reload, so their bubbles turn into "Message deleted".
    /// Agent: READS json(user_id, peer_user_id, cleared_for_peer); WRITES threads via
    /// clearChatLocally; CALLS loadThread / refreshConversations. The contact is left as it is.
    private func handleConversationDeletedEvent(_ json: [String: Any]) {
        guard let me = sessionController?.userID,
              let initiatorString = json["user_id"] as? String,
              let initiator = UUID(uuidString: initiatorString),
              let otherString = json["peer_user_id"] as? String,
              let other = UUID(uuidString: otherString)
        else { return }

        // "Delete All Notes" on another device of mine: Notes empties here too. Notes are not
        // in the chat list, so there is nothing to refresh.
        if notesIngest.routeConversationDeleted(json, me: me) == .cleared {
            clearChatLocally(peerUserID: NotesIdentity.storeKey)
            return
        }

        let initiatedHere = initiator == me
        // The chat this is about is always "the participant that isn't me".
        let peer = initiatedHere ? other : initiator
        let threadPeer = NotesIdentity.storeKey(forServerPeer: peer, me: me)
        let clearedForPeer = json["cleared_for_peer"] as? Bool ?? false

        if initiatedHere || clearedForPeer {
            clearChatLocally(peerUserID: threadPeer)
        } else {
            // We keep our own history; refetch so their messages come back as tombstones. The
            // user may be in another chat: that one stays active, and this one keeps counting unread.
            Task { await loadThread(peerUserID: threadPeer, activate: false, reconcile: true) }
        }

        Task {
            await refreshConversations(force: true)
        }
    }

    /// The peer read our messages: tick them "read".
    ///
    /// Human: The server sends `message.read` to the reader's other devices too
    /// (`routes/messages.rs` `publish_bulk_read` / `fanout_message_read`). Reading a chat on our
    /// iPad used to mark our own sent messages "read" on this iPhone, before the peer saw them.
    /// Our own reads are ignored here; the unread badge follows `conversation.read`.
    /// (android-port decision D8b, conversation-thread §24.3.)
    private func handleReadEvent(_ json: [String: Any]) {
        guard Self.isPeerRead(json, me: sessionController?.userID) else { return }
        // Single-message read or bulk up_to.
        if let upToString = json["up_to_message_id"] as? String,
           let upTo = UUID(uuidString: upToString)
        {
            markOwnMessagesRead(upToMessageID: upTo)
            return
        }
        guard let idString = json["message_id"] as? String,
              let messageID = UUID(uuidString: idString)
        else { return }
        // Single read also implies all earlier own messages in that thread are read
        // once the peer has opened the chat; mark this one and promote earlier.
        markOwnMessagesRead(upToMessageID: messageID)
    }

    /// False for a `message.read` whose reader (`user_id`) is this account: one of our own
    /// devices read the peer's messages. An event without a readable `user_id` counts as the
    /// peer's, as before (older servers).
    nonisolated static func isPeerRead(_ json: [String: Any], me: UUID?) -> Bool {
        guard let me,
              let readerString = json["user_id"] as? String,
              let reader = UUID(uuidString: readerString)
        else { return true }
        return reader != me
    }

    /// Raises receipt status for a message (never lowers it).
    private func updateReceipt(messageID: UUID, atLeast status: MessageReceiptStatus) {
        for (peerID, thread) in threads {
            guard let idx = thread.firstIndex(where: { $0.id == messageID && $0.isMine }) else {
                continue
            }
            var copy = thread
            let current = copy[idx].receipt
            if status.rank > current.rank {
                copy[idx].receipt = status
                threads[peerID] = copy
                persistThread(peerID)
            }
            return
        }
    }

    /// Marks every outbound message at or before `upToMessageID` (by createdAt) as read.
    private func markOwnMessagesRead(upToMessageID: UUID) {
        for (peerID, thread) in threads {
            guard let anchor = thread.first(where: { $0.id == upToMessageID }) else { continue }
            var copy = thread
            var changed = false
            for i in copy.indices where copy[i].isMine {
                if copy[i].createdAt <= anchor.createdAt || copy[i].id == upToMessageID {
                    if copy[i].receipt != .read {
                        copy[i].receipt = .read
                        changed = true
                    }
                }
            }
            if changed {
                threads[peerID] = copy
                persistThread(peerID)
            }
        }
    }

    private func receiptStatus(from dto: MessageDTO) -> MessageReceiptStatus {
        MessageDecoder.receiptStatus(from: dto)
    }

    private func handleTyping(_ json: [String: Any]) {
        guard let userString = json["user_id"] as? String,
              let userID = UUID(uuidString: userString),
              let isTyping = json["is_typing"] as? Bool
        else { return }
        setPeerTyping(userID, isTyping)
    }

    private func handleRecording(_ json: [String: Any]) {
        guard let userString = json["user_id"] as? String,
              let userID = UUID(uuidString: userString),
              let isRecording = json["is_recording"] as? Bool
        else { return }
        setPeerRecording(userID, isRecording)
    }

    private func handlePresence(_ json: [String: Any]) {
        guard let userString = json["user_id"] as? String,
              let userID = UUID(uuidString: userString),
              let online = json["online"] as? Bool
        else { return }
        var lastSeen: Date?
        if let last = json["last_seen_at"] as? String {
            lastSeen = ISO8601DateFormatter.date(fromAPI: last)
        }
        let presence = PresenceDTO(userId: userID, online: online, lastSeenAt: lastSeen)
        if presenceByUser[userID] != presence { presenceByUser[userID] = presence }
        if !online {
            setPeerTyping(userID, false)
            setPeerRecording(userID, false)
        }
    }

    private func ingestIncoming(_ dto: MessageDTO) async {
        guard let me = sessionController?.userID,
              let material = cryptoController?.material,
              let token = sessionController?.bearerToken
        else { return }

        // Notes first: a note of mine from another device (or the echo of a send from here)
        // files under Notes, never under `me`. A candidate sealed to someone else (my message
        // to a brand-new peer) is refused by the decoder, which then caches nothing, and goes on
        // to the peer path below; so does one that does not open outside the self conversation.
        let route = await notesIngest.routeNew(
            dto,
            me: me,
            listed: Set(conversations.map(\.id))
        ) { candidate in
            let outcome = await self.decodeMessage(
                candidate,
                me: me,
                material: material,
                token: token,
                chatPeerUserID: me
            )
            if outcome.refused { return .refused }
            return outcome.unopened ? .unopened(outcome.message) : .opened(outcome.message)
        }
        switch route {
        case let .note(note):
            absorbLiveNote(note, dto: dto)
            return
        case let .removed(noteID):
            // Deleted here already; whatever a decode in flight cached goes again.
            purgeLocalMessageArtifacts(messageIDs: [noteID])
            return
        case .cleared, .notNotes:
            break
        }

        let peerID = dto.senderUserId == me
            ? (conversations.first(where: { $0.id == dto.conversationId })?.peer.id
                ?? threads.first(where: { $0.value.contains(where: { $0.id == dto.id }) })?.key)
            : dto.senderUserId

        // Prefer peer from conversation list or sender.
        let resolvedPeer = peerID ?? dto.senderUserId

        // The chat it is filed under (below) is the one its sealed recipient must be (security
        // audit M7); Notes is me. My own message from another device to a chat this device does
        // not know yet has none to check against: it opens, and the chat's history checks it
        // once the chat is listed.
        let decoded = await decodeMessage(
            dto,
            me: me,
            material: material,
            token: token,
            chatPeerUserID: peerID.map { $0 == Self.notesPeerID ? me : $0 }
        )
        let chat = decoded.message
        // Acked once decoded: one sealed for someone else was not delivered here.
        if dto.senderUserId != me, !decoded.refused {
            try? await messagesService.markDelivered(messageID: dto.id, token: token)
        }
        // Attach to correct peer thread: if I sent from another device, peer is recipient.
        let threadPeer: UUID
        if dto.senderUserId == me {
            // Multi-device echo — find peer from conversations.
            if let conv = conversations.first(where: { $0.id == dto.conversationId }) {
                threadPeer = conv.peer.id
            } else {
                threadPeer = resolvedPeer
            }
        } else {
            threadPeer = dto.senderUserId
        }

        if dto.contentType == MessageAnnotation.contentType {
            // A transcript shared by the other side (or our other device): not a new message,
            // so no bubble, no unread badge — it fills in the voice note it points at.
            if let shared = MessageAnnotation.parseTranscript(chat.text) {
                pendingSharedTranscripts.note(shared.text, for: shared.messageID, inChat: threadPeer)
            }
            if let current = threads[threadPeer] {
                let updated = pendingSharedTranscripts.fold(into: current, chat: threadPeer)
                if updated != current {
                    threads[threadPeer] = updated
                    persistThread(threadPeer)
                }
            }
            return
        }

        var thread = threads[threadPeer] ?? []
        if !thread.contains(where: { $0.id == chat.id }) {
            thread.append(chat)
            thread = pendingSharedTranscripts.fold(into: thread, chat: threadPeer)
            // Their message is what the typing/recording was for: it takes the indicator's place.
            if !chat.isMine {
                setPeerTyping(dto.senderUserId, false)
                setPeerRecording(dto.senderUserId, false)
            }
            threads[threadPeer] = thread
            if !chat.isMine, !isReading(threadPeer) {
                unreadCountByPeer[threadPeer, default: 0] += 1
                updateBadge()
            }
            if !chat.isMine, isReading(threadPeer) {
                didReadChat(threadPeer)
            }
            if chat.isMine {
                // Written on our other device: the chat has been read there.
                markReadLocally(threadPeer, conversationID: dto.conversationId, through: dto.createdAt)
            } else {
                NotificationsController.shared.announce(
                    kind: .message,
                    peerUserID: threadPeer,
                    username: username(for: threadPeer),
                    conversationID: dto.conversationId,
                    text: chat.deleted ? nil : (chat.kind == .file ? chat.filePreviewText : chat.text),
                    muted: isMuted(threadPeer)
                )
            }
        }
        await refreshConversations(force: true)
        persistSnapshot()
    }

    /// Applies a live note routed by `NotesIngest` to the Notes thread.
    ///
    /// Human: A note is merged by id (shown once, Review Focus 5); a shared transcript fills in
    /// the Notes voice note it points at, unless that note was deleted. Notes count no unread
    /// and announce nothing: every note is mine.
    /// Agent: CALLS notesSync.absorbLive; WRITES threads[Notes] (+ persistThread) when a
    /// transcript folds in. No network.
    private func absorbLiveNote(_ note: ChatMessage, dto: MessageDTO) {
        let key = NotesIdentity.storeKey
        if dto.contentType == MessageAnnotation.contentType {
            if let shared = MessageAnnotation.parseTranscript(note.text),
               !notesSync.isDeleted(shared.messageID)
            {
                pendingSharedTranscripts.note(shared.text, for: shared.messageID, inChat: key)
            }
        } else {
            notesSync.absorbLive(note, clientMessageID: dto.clientMessageId)
        }
        guard let current = threads[key] else { return }
        let updated = pendingSharedTranscripts.fold(into: current, chat: key)
        if updated != current {
            threads[key] = updated
            persistThread(key)
        }
    }

    private func decodeMessage(
        _ dto: MessageDTO,
        me: UUID,
        material: IdentityKeyMaterial,
        token: String,
        chatPeerUserID: UUID? = nil,
        forcePeerUserID: UUID? = nil
    ) async -> MessageDecoder.Outcome {
        let outcome = await MessageDecoder.decodeChecked(
            dto,
            context: MessageDecoder.Context(
                me: me,
                material: material,
                token: token,
                conversations: conversations,
                threads: threads,
                local: local,
                mediaService: mediaService,
                resolvePeerIdentityPublicKey: { [weak self] peerID, tok in
                    guard let self else { throw APIError.decoding }
                    // Notes: peer is self — identity is our own key.
                    if peerID == me {
                        return material.identityPublicKeyData
                    }
                    return try await self.resolvePeerIdentityPublicKey(peerUserID: peerID, token: tok)
                },
                chatPeerUserID: chatPeerUserID
            )
        )
        var message = outcome.message
        if let forcePeerUserID, message.peerUserID != forcePeerUserID {
            message = ChatMessage(
                id: message.id,
                peerUserID: forcePeerUserID,
                senderUserID: message.senderUserID,
                text: message.text,
                createdAt: message.createdAt,
                createdAtWire: message.createdAtWire,
                isMine: message.isMine,
                deleted: message.deleted,
                receipt: message.receipt,
                kind: message.kind,
                mediaObjectId: message.mediaObjectId,
                imageWidth: message.imageWidth,
                imageHeight: message.imageHeight,
                imageData: message.imageData,
                previewData: message.previewData,
                mediaByteCount: message.mediaByteCount,
                voiceData: message.voiceData,
                videoData: message.videoData,
                voiceDurationMs: message.voiceDurationMs,
                voiceWaveform: message.voiceWaveform,
                transcript: message.transcript,
                sendError: message.sendError,
                pendingSync: message.pendingSync,
                replyTo: message.replyTo,
                linkPreview: message.linkPreview,
                fileName: message.fileName,
                fileStored: message.fileStored,
                filePageCount: message.filePageCount,
                fileTitle: message.fileTitle,
                fileArtist: message.fileArtist,
                voiceTake: message.voiceTake
            )
        }
        return MessageDecoder.Outcome(message: message, refused: outcome.refused, unopened: outcome.unopened)
    }

    /// Cached (TOFU) key for decrypt. Fetches in the background to detect identity rotation.
    ///
    /// Throws `PeerIdentityError.unavailable` while the pin cannot be read (the phone is
    /// locked): an unreadable pin is not "no pin", so the server's key is neither trusted nor
    /// saved then (security audit M8).
    private func resolvePeerIdentityPublicKey(peerUserID: UUID, token: String) async throws -> Data {
        switch peerKeys.pin(for: peerUserID) {
        case let .pinned(cached):
            if !verifiedPeerIDs.contains(peerUserID) {
                verifiedPeerIDs.insert(peerUserID)
                Task { await self.verifyPeerIdentity(peerUserID, token: token) }
            }
            return cached
        case .unavailable:
            throw PeerIdentityError.unavailable
        case .notPinned:
            break
        }
        let fetched = try await fetchPeerIdentityKey(peerUserID: peerUserID, token: token)
        // The phone may have locked, or another first use pinned a key, during the fetch.
        switch peerKeys.pin(for: peerUserID) {
        case let .pinned(pinned):
            return pinned
        case .unavailable:
            throw PeerIdentityError.unavailable
        case .notPinned:
            peerKeys.save(userID: peerUserID, publicKeyBase64: fetched.base64EncodedString())
            return fetched
        }
    }

    /// Sending must not use a superseded key, and must not silently switch to a new one.
    private func peerIdentityForSending(peerUserID: UUID, token: String) async throws -> Data {
        await verifyPeerIdentity(peerUserID, token: token)
        if identityChanges[peerUserID] != nil {
            throw PeerIdentityError.changed
        }
        return try await resolvePeerIdentityPublicKey(peerUserID: peerUserID, token: token)
    }

    func identityChange(for peerUserID: UUID) -> PeerIdentityChange? {
        identityChanges[peerUserID]
    }

    func peerSafetyVerified(_ peerUserID: UUID) -> Bool {
        verifiedPeers.contains(peerUserID) || peerKeys.isVerified(peerUserID)
    }

    /// The safety number on the call screen, or on the contact, was compared.
    func confirmPeerSafety(_ peerUserID: UUID) {
        guard peerKeys.pin(for: peerUserID).key != nil else { return }
        peerKeys.setVerified(peerUserID, true)
        verifiedPeers.insert(peerUserID)
    }

    /// The number to compare with the contact's own phone.
    ///
    /// Human: While a key change waits for "Trust new key", this is the new key's number: that
    /// is the one the contact's phone shows, so the two can be compared before trusting it. The
    /// old pinned key's number matched nothing the contact could ever see (android-port
    /// decision P10b, contacts §8.3). Nothing else changes: the pin stays the old key until
    /// it is trusted.
    func safetyNumber(for peerUserID: UUID) -> String? {
        guard let local = cryptoController?.material?.identityPublicKeyData,
              let peer = Self.safetyNumberKey(
                  pinned: peerKeys.pin(for: peerUserID).key,
                  change: identityChanges[peerUserID]
              )
        else { return nil }
        return IdentitySafetyNumber.displayString(localIdentity: local, peerIdentity: peer)
    }

    /// The peer key a safety number is computed from: a pending change's new key, else the pin.
    static func safetyNumberKey(pinned: Data?, change: PeerIdentityChange?) -> Data? {
        change?.currentKey ?? pinned
    }

    func refreshPeerIdentity(_ peerUserID: UUID) async {
        guard let token = sessionController?.bearerToken else { return }
        await verifyPeerIdentity(peerUserID, token: token)
        if peerKeys.pin(for: peerUserID) == .notPinned {
            _ = try? await resolvePeerIdentityPublicKey(peerUserID: peerUserID, token: token)
        }
    }

    /// Caller has verified the new key (safety number) out of band.
    func acceptNewPeerIdentity(_ peerUserID: UUID) {
        guard let change = identityChanges[peerUserID] else { return }
        peerKeys.save(userID: peerUserID, publicKeyBase64: change.currentKey.base64EncodedString())
        peerKeys.setVerified(peerUserID, false)
        verifiedPeers.remove(peerUserID)
        RatchetSessionStore.delete(peerUserID: peerUserID)
        identityChanges[peerUserID] = nil
        verifiedPeerIDs.insert(peerUserID)
        Task { _ = try? await callSecret(for: peerUserID) }
    }

    // MARK: - Calls

    /// `peerUserID`'s call secret (docs/calls.md), from the pinned identity key; kept for the
    /// lock screen too. Throws `PeerIdentityError.changed` while their key change is unverified,
    /// and `CallSecretError.chatsLocked` while the pin cannot be read.
    func callSecret(for peerUserID: UUID) async throws -> SymmetricKey {
        guard let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else { throw CallSecretError.chatsLocked }
        let peerKey: Data
        do {
            peerKey = try await peerIdentityForSending(peerUserID: peerUserID, token: token)
        } catch PeerIdentityError.unavailable {
            // Never from a key the server sends while the pin is out of reach (security audit M8).
            throw CallSecretError.chatsLocked
        }
        let secret = try CallCrypto.callSecret(
            ourPrivateKey: material.agreementPrivateKey,
            ourPublicKey: material.identityPublicKeyData,
            peerPublicKey: peerKey
        )
        CallSecretStore.save(secret, for: peerUserID)
        return secret
    }

    /// Derives each contact's call secret while the chats are unlocked, so a call from any of
    /// them can be answered on a locked phone. A contact whose key changed gets none until the
    /// new key is accepted. Nothing is derived while the phone is locked: the pins cannot be read
    /// then, and a key the server sends must not stand in for them (security audit M8).
    func refreshCallSecrets() async {
        guard UIApplication.shared.isProtectedDataAvailable,
              let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else { return }
        for peer in contacts.map(\.userId) {
            guard identityChanges[peer] == nil,
                  let peerKey = try? await resolvePeerIdentityPublicKey(peerUserID: peer, token: token),
                  identityChanges[peer] == nil,
                  let secret = try? CallCrypto.callSecret(
                      ourPrivateKey: material.agreementPrivateKey,
                      ourPublicKey: material.identityPublicKeyData,
                      peerPublicKey: peerKey
                  )
            else {
                if identityChanges[peer] != nil { CallSecretStore.delete(for: peer) }
                continue
            }
            CallSecretStore.save(secret, for: peer)
        }
    }

    private func verifyPeerIdentity(_ peerUserID: UUID, token: String) async {
        do {
            let fetched = try await fetchPeerIdentityKey(peerUserID: peerUserID, token: token)
            switch peerKeys.pin(for: peerUserID) {
            case .unavailable:
                // Locked phone: nothing to compare with, which is not "no pin". Decide nothing
                // and compare again on the next use.
                verifiedPeerIDs.remove(peerUserID)
                return
            case let .pinned(cached) where cached != fetched:
                identityChanges[peerUserID] = PeerIdentityChange(previousKey: cached, currentKey: fetched)
                // Calls wait for the safety number, like messages.
                CallSecretStore.delete(for: peerUserID)
            case .pinned, .notPinned:
                break
            }
            verifiedPeerIDs.insert(peerUserID)
        } catch {
            // Unreachable server: keep the cached key; do not invent a change.
        }
    }

    private func fetchPeerIdentityKey(peerUserID: UUID, token: String) async throws -> Data {
        let identity = try await keyBundleService.fetchIdentity(
            userID: peerUserID,
            bearerToken: token
        )
        guard let data = Data(base64Encoded: identity.identityKey) else {
            throw APIError.decoding
        }
        return data
    }

    // MARK: - Local persistence (delegates to MessagingLocalRepository)

    private func hydrateFromDisk() {
        let state = local.hydrate(userID: sessionController?.userID)

        if contacts.isEmpty, !state.contacts.isEmpty {
            contacts = state.contacts
            hasLoadedContacts = true
        }
        if incomingRequests.isEmpty, !state.incomingRequests.isEmpty {
            incomingRequests = state.incomingRequests
        }
        if conversations.isEmpty, !state.conversations.isEmpty {
            conversations = state.conversations
            hasLoadedChats = true
        }

        var restoredThreads = threads
        for (peerID, messages) in state.threads {
            if restoredThreads[peerID]?.isEmpty == false { continue }
            restoredThreads[peerID] = messages
        }
        if restoredThreads[Self.notesPeerID] == nil {
            restoredThreads[Self.notesPeerID] = []
        }
        threads = restoredThreads

        var unread = unreadCountByPeer
        for (peerID, count) in state.unreadByPeer {
            unread[peerID] = count
        }
        unreadCountByPeer = unread
    }

    private func persistSnapshot() {
        let dropped = local.persist(
            userID: sessionController?.userID,
            contacts: contacts,
            incomingRequests: incomingRequests,
            conversations: conversations,
            threads: threads.mapValues { settledReactions($0) },
            unreadByPeer: unreadCountByPeer
        )
        if !dropped.isEmpty {
            for (peerID, messages) in threads {
                let kept = messages.filter { !dropped.contains($0.id) }
                if kept.count != messages.count {
                    threads[peerID] = kept
                }
            }
        }
    }

    /// Persist a single peer after send/load without rewriting every thread file.
    /// Internal for `NotesThreadHost`; a thread that is gone saves the whole snapshot instead.
    func persistThread(_ peerID: UUID) {
        guard let messages = threads[peerID] else {
            persistSnapshot()
            return
        }
        local.persistThread(
            peerID: peerID,
            messages: settledReactions(messages),
            userID: sessionController?.userID,
            conversations: conversations,
            contacts: contacts,
            incomingRequests: incomingRequests,
            unreadByPeer: unreadCountByPeer
        )
    }

    /// Writes a text note to the Notes thread at once, then sends it to the self conversation.
    ///
    /// Human: Offline the note stays on this device only, as before. Online it is sealed to my
    /// own identity and replaces its bubble with the server copy (`NotesSync.adoptSent`).
    /// Agent: WRITES threads + sealed plaintext; HTTP via `deliverPendingText` (peer = me).
    private func appendAndSyncNote(
        text: String,
        replyTo: MessageReplyReference? = nil,
        linkPreview: LinkPreview? = nil
    ) async {
        let peerUserID = Self.notesPeerID
        let me = sessionController?.userID ?? peerUserID
        let (noteWire, sealedPreview) = Self.textWire(
            body: text,
            replyTo: replyTo,
            linkPreview: linkPreview
        )
        var message = ChatMessage(
            id: UUID(),
            peerUserID: peerUserID,
            senderUserID: me,
            text: text,
            createdAt: Date(),
            isMine: true,
            deleted: false,
            receipt: .sent,
            kind: .text,
            replyTo: replyTo
        )
        message.linkPreview = sealedPreview
        var list = threads[peerUserID] ?? []
        list.append(message)
        threads[peerUserID] = list
        let wireText = noteWire
        local.saveSealedPlaintext(messageID: message.id, senderUserID: me, text: wireText)
        persistThread(peerUserID)

        // Multi-device: sealed to my own identity and sent to the self conversation.
        guard connectivity.isOnline,
              let token = sessionController?.bearerToken,
              let realMe = sessionController?.userID,
              let material = cryptoController?.material
        else { return }

        notesSync.beginSend(optimisticID: message.id)
        do {
            let sent = try await deliverPendingText(
                messageID: message.id,
                text: wireText,
                peerUserID: NotesIdentity.serverPeer(forStoreKey: peerUserID, me: realMe),
                me: realMe,
                material: material,
                token: token
            )
            // Re-keyed to the server's id: the sealed plaintext is stored under it, and delete
            // and the next reload match on it. The client id's cached copy goes.
            if await adoptSentNote(sent, optimisticID: message.id, conversationID: nil), sent.id != message.id {
                local.removeCaches(messageIDs: [message.id])
            }
        } catch {
            notesSync.endSend(optimisticID: message.id)
            if var notes = threads[peerUserID],
               let idx = notes.firstIndex(where: { $0.id == message.id })
            {
                notes[idx].pendingSync = true
                threads[peerUserID] = notes
                persistThread(peerUserID)
            }
        }
    }

    /// Returns the delivered message as the server keyed it (`dto.id` ≠ the client id).
    @discardableResult
    private func deliverPendingText(
        messageID: UUID,
        text: String,
        peerUserID: UUID,
        me: UUID,
        material: IdentityKeyMaterial,
        token: String,
        replyTo: MessageReplyReference? = nil,
        linkPreview: LinkPreview? = nil
    ) async throws -> ChatMessage {
        let peerPub = try await peerIdentityForSending(peerUserID: peerUserID, token: token)
        // A reply / preview seals body + extras together, and every message names its recipient
        // (security audit M7): `peerUserID`, me in Notes. A Notes wire comes ready made (quote
        // or preview), so the recipient is added to it rather than wrapped around.
        let (unboundWire, sealedPreview) = Self.textWire(
            body: text,
            replyTo: replyTo,
            linkPreview: linkPreview,
            to: peerUserID
        )
        let wireText = MessageTextPayload.bound(unboundWire, to: peerUserID)
        let sealed = try MessageCrypto.seal(
            plaintext: Data(wireText.utf8),
            peerUserID: peerUserID,
            toPeerIdentityPublicKey: peerPub,
            ourPrivateKey: material.agreementPrivateKey,
            ourIdentityPublicKey: material.identityPublicKeyData,
            ourUserID: me
        )
        let dto = try await messagesService.send(
            SendMessageRequest(
                peerUserId: peerUserID,
                clientMessageId: messageID,
                contentType: "text",
                ciphertext: sealed.base64EncodedString()
            ),
            token: token
        )
        // Cache what was sealed (quote included) so a later decode rebuilds the same bubble.
        local.saveSealedPlaintext(messageID: dto.id, senderUserID: dto.senderUserId, text: wireText)
        let sent = ChatMessage(
            id: dto.id,
            peerUserID: peerUserID,
            senderUserID: me,
            text: text,
            createdAt: dto.createdAt,
            createdAtWire: dto.createdAtWire,
            isMine: true,
            deleted: false,
            receipt: receiptStatus(from: dto),
            replyTo: replyTo,
            linkPreview: sealedPreview
        )
        if var list = threads[peerUserID],
           let idx = list.firstIndex(where: { $0.id == messageID })
        {
            list[idx] = sent
            threads[peerUserID] = list
        } else {
            var list = threads[peerUserID] ?? []
            if !list.contains(where: { $0.id == sent.id }) {
                list.append(sent)
                threads[peerUserID] = list
            }
        }
        persistSnapshot()
        return sent
    }

    /// Plaintext for a text message, with the link preview trimmed to what fits.
    ///
    /// Human: The preview must never be the reason a message can't be sent. Sealed three times
    /// and base64-expanded, plaintext much past 12 KB overflows the server's 64 KiB envelope
    /// cap, so a long message first loses the preview's thumbnail, then its description, then
    /// the preview itself.
    /// Agent: RETURNS the wire string and the preview actually sealed (nil when dropped).
    static func textWire(
        body: String,
        replyTo: MessageReplyReference?,
        linkPreview: LinkPreview?,
        to recipient: UUID? = nil
    ) -> (wire: String, sealedPreview: LinkPreview?) {
        guard var preview = linkPreview else {
            return (MessageTextPayload.wire(body: body, replyTo: replyTo), nil)
        }
        var candidates: [LinkPreview] = [preview]
        preview.thumbnail = nil
        candidates.append(preview)
        preview.summary = nil
        candidates.append(preview)
        // Measured with the recipient that is sealed along (security audit M7), when it is known.
        for candidate in candidates {
            let wire = MessageTextPayload.wire(body: body, replyTo: replyTo, linkPreview: candidate, to: recipient)
            if wire.utf8.count <= maxMediaPayloadPlaintextBytes {
                return (wire, candidate)
            }
        }
        return (MessageTextPayload.wire(body: body, replyTo: replyTo), nil)
    }

    /// Flushes queued outbound messages after reconnect.
    ///
    /// Human: Also retries the server deletes still owed for notes deleted while they were
    /// sending (`NotesSync.flushPendingDeletes`); this runs on start and whenever we reconnect.
    private func flushPendingSends() async {
        await outboundQueue.flush { [weak self] in
            await self?.performPendingFlush()
        }
        await notesSync.flushPendingDeletes()
    }

    private func performPendingFlush() async {
        guard connectivity.isOnline,
              let token = sessionController?.bearerToken,
              let me = sessionController?.userID,
              let material = cryptoController?.material
        else { return }

        let pending = OutboundPending.items(from: threads, notesPeerID: Self.notesPeerID)
        for item in pending {
            switch item {
            case let .text(messageID, peerID, text):
                let queued = threads[peerID]?.first(where: { $0.id == messageID })
                do {
                    // A queued link message always goes as text: the inline thumbnail survives
                    // a restart, the large image may not.
                    try await deliverPendingText(
                        messageID: messageID,
                        text: text,
                        peerUserID: peerID,
                        me: me,
                        material: material,
                        token: token,
                        replyTo: queued?.replyTo,
                        linkPreview: queued?.linkPreview
                    )
                } catch {
                    // Leave pending; try again next reconnect.
                }
            case let .image(messageID, peerID, caption):
                guard let thread = threads[peerID],
                      let message = thread.first(where: { $0.id == messageID }),
                      let data = message.imageData ?? local.sealedMedia(for: messageID)
                else { continue }
                let size = MediaCrypto.pixelSize(for: data)
                let encoded = EncodedImage(
                    data: data,
                    width: size?.width ?? message.imageWidth ?? 0,
                    height: size?.height ?? message.imageHeight ?? 0,
                    mime: MediaCrypto.mimeType(for: data)
                )
                if var list = threads[peerID],
                   let idx = list.firstIndex(where: { $0.id == messageID })
                {
                    list[idx].receipt = .sending
                    list[idx].sendError = nil
                    threads[peerID] = list
                }
                do {
                    try await finishImageSend(
                        optimisticID: messageID,
                        peerUserID: peerID,
                        me: me,
                        material: material,
                        token: token,
                        encoded: encoded,
                        caption: caption,
                        replyTo: message.replyTo
                    )
                } catch {
                    markImageFailed(
                        optimisticID: messageID,
                        peerUserID: peerID,
                        error: SessionController.userMessage(for: error)
                    )
                }
            case let .video(messageID, peerID, caption):
                guard let thread = threads[peerID],
                      let message = thread.first(where: { $0.id == messageID }),
                      let data = message.videoData ?? local.sealedMedia(for: messageID)
                else { continue }
                let encoded = EncodedVideo(
                    data: data,
                    width: message.imageWidth ?? 0,
                    height: message.imageHeight ?? 0,
                    durationMs: message.voiceDurationMs ?? 0,
                    mime: "video/mp4",
                    thumbnailJPEG: message.imageData
                )
                if var list = threads[peerID],
                   let idx = list.firstIndex(where: { $0.id == messageID })
                {
                    list[idx].receipt = .sending
                    list[idx].sendError = nil
                    threads[peerID] = list
                }
                do {
                    try await finishVideoSend(
                        optimisticID: messageID,
                        peerUserID: peerID,
                        me: me,
                        material: material,
                        token: token,
                        encoded: encoded,
                        caption: caption,
                        replyTo: message.replyTo
                    )
                } catch {
                    markVideoFailed(
                        optimisticID: messageID,
                        peerUserID: peerID,
                        error: SessionController.userMessage(for: error)
                    )
                }
            case let .voice(messageID, peerID):
                guard let thread = threads[peerID],
                      let message = thread.first(where: { $0.id == messageID }),
                      let data = message.voiceData ?? local.sealedMedia(for: messageID)
                else { continue }
                if var list = threads[peerID],
                   let idx = list.firstIndex(where: { $0.id == messageID })
                {
                    list[idx].receipt = .sending
                    list[idx].sendError = nil
                    threads[peerID] = list
                }
                do {
                    // A Notes voice note goes to the self conversation (peer = me).
                    try await finishVoiceSend(
                        optimisticID: messageID,
                        peerUserID: NotesIdentity.serverPeer(forStoreKey: peerID, me: me),
                        storePeerID: peerID,
                        me: me,
                        material: material,
                        token: token,
                        audioData: data,
                        durationMs: message.voiceDurationMs ?? 0,
                        waveform: message.voiceWaveform,
                        transcript: message.transcript,
                        displayText: message.text,
                        replyTo: message.replyTo,
                        // A retried note of a take is sealed with its place again.
                        take: message.voiceTake
                    )
                } catch {
                    markVoiceFailed(
                        optimisticID: messageID,
                        peerUserID: peerID,
                        error: SessionController.userMessage(for: error)
                    )
                }
            case let .file(messageID, peerID):
                // Not one that is still sealing or uploading: a 2 GB file goes up once.
                guard mediaTransfers[messageID] == nil,
                      threads[peerID]?.contains(where: { $0.id == messageID }) == true,
                      local.hasFileBlob(messageID)
                else { continue }
                if var list = threads[peerID],
                   let idx = list.firstIndex(where: { $0.id == messageID })
                {
                    list[idx].receipt = .sending
                    list[idx].sendError = nil
                    threads[peerID] = list
                    beginTransfer(messageID, isUpload: true, phase: .transferring, totalBytes: list[idx].mediaByteCount)
                }
                do {
                    // The same sealed bytes and payload as the first attempt.
                    try await finishFileSend(
                        optimisticID: messageID,
                        peerUserID: peerID,
                        me: me,
                        material: material,
                        token: token,
                        trackingTransfer: true
                    )
                    endTransfer(messageID)
                } catch {
                    markFileFailed(
                        optimisticID: messageID,
                        peerUserID: peerID,
                        error: SessionController.userMessage(for: error)
                    )
                }
            }
        }
        await refreshConversations(force: true)
    }
}

// MARK: - Reactions

extension MessagingController {
    struct ReactionFailure: Equatable, Sendable {
        let id = UUID()
        let messageID: UUID
        let message: String
    }

    fileprivate struct ReactionIntent {
        let storePeerID: UUID
        /// Our whole set; empty removes our record.
        let emojis: [String]
    }

    fileprivate struct ReactionRollback {
        /// Our record as the server last confirmed it (nil: we had none). The next write is
        /// built on it (`base_seq`), and a failed save puts it back.
        var entry: MessageReaction?
        /// The chat's catch-up cursor when the first tap went out. If the save fails, catch-up
        /// goes back here: a change from our other device ignored meanwhile (our tap was
        /// pending) comes back.
        var cursor: Int64?
    }

    /// A message has a server id and can carry reactions: not deleted, not still sending, and
    /// not in Notes, which take no reactions (`NotesPolicy.allowsReactions`).
    func canReact(to message: ChatMessage) -> Bool {
        !message.deleted
            && NotesPolicy.policy(for: message.peerUserID).allowsReactions
            && !message.pendingSync
            && message.receipt != .sending
            && message.receipt != .failed
            && message.sendError == nil
    }

    /// The emoji we show on `message`, oldest first, unconfirmed changes included.
    func myReactions(on message: ChatMessage) -> [String] {
        guard let me = sessionController?.userID else { return [] }
        return ReactionMerge.emojis(of: me, in: message.reactions)
    }

    /// Picking an emoji: takes it back when it is ours, otherwise adds it — past the server's
    /// limit our oldest goes (`ReactionMerge.toggled`).
    func toggleReaction(_ emoji: String, on messageID: UUID, peerUserID: UUID) {
        guard let message = threads[peerUserID]?.first(where: { $0.id == messageID }) else { return }
        let next = ReactionMerge.toggled(emoji, in: myReactions(on: message), limit: reactionLimit)
        setMyReactions(next, on: messageID, peerUserID: peerUserID)
    }

    /// Reads the server's settings for clients (the reaction limit); keeps the last answer.
    func refreshServerConfig() async {
        guard let token = sessionController?.bearerToken,
              let config = try? await messagesService.clientConfig(token: token)
        else { return }
        let limit = max(1, config.reactions.maxPerUser)
        guard limit != reactionLimit else { return }
        reactionLimit = limit
        UserDefaults.standard.set(limit, forKey: Self.reactionLimitKey)
    }

    /// Shows our reaction at once and saves it in the background.
    ///
    /// Human: One request per message at a time. Taps while it runs only update what we want;
    /// when it returns, one more request carries the last choice. If that fails the chip goes
    /// back to what the server holds and `reactionFailure` is set.
    /// Agent: WRITES threads[peerUserID] (pending entry); CALLS drainReactionIntents.
    func setMyReactions(_ emojis: [String], on messageID: UUID, peerUserID: UUID) {
        guard let me = sessionController?.userID,
              var thread = threads[peerUserID],
              let index = thread.firstIndex(where: { $0.id == messageID }),
              canReact(to: thread[index]),
              emojis.allSatisfy(MessageReactionPayload.isSingleEmoji),
              Set(emojis).count == emojis.count
        else { return }
        let reactions = thread[index].reactions
        let current = reactions.first(where: { $0.userID == me })
        guard (current?.emojis ?? []) != emojis else { return }

        if reactionSendTasks[messageID] == nil {
            reactionRollback[messageID] = ReactionRollback(entry: current, cursor: reactionCursors()[peerUserID])
        }
        let optimistic = MessageReaction(userID: me, emojis: emojis, seq: current?.seq ?? 0, pending: true)
        thread[index].reactions = ReactionMerge.replacing(me, with: optimistic, in: reactions)
        threads[peerUserID] = thread
        noteReactionsChanged(peerUserID)

        reactionIntents[messageID] = ReactionIntent(storePeerID: peerUserID, emojis: emojis)
        if reactionSendTasks[messageID] == nil {
            reactionSendTasks[messageID] = Task { [weak self] in
                await self?.drainReactionIntents(messageID)
            }
        }
    }

    /// Rounds a save may lose to our other device writing first before its set stands.
    private static let maxReactionRebases = 3

    private func drainReactionIntents(_ messageID: UUID) async {
        var storePeerID: UUID?
        var rebases = 0
        /// The set of a save whose answer never came: it may have landed all the same.
        var unanswered: [String]?
        while let intent = reactionIntents.removeValue(forKey: messageID) {
            storePeerID = intent.storePeerID
            guard let me = sessionController?.userID else { break }
            let base = reactionRollback[messageID]?.entry
            do {
                let result = try await sendReaction(intent, base: base, messageID: messageID)
                // Signed out while it ran (`cancelReactionWork`): its outcome is no one's now.
                if Task.isCancelled { return }
                switch result {
                case let .saved(dto):
                    unanswered = nil
                    rebases = 0
                    // 204 on a removal: the server held none, which is what we wanted.
                    let confirmed = dto.map { MessageReaction(userID: me, emojis: intent.emojis, seq: $0.seq) }
                        ?? base.map { MessageReaction(userID: me, emojis: [], seq: $0.seq) }
                    reactionRollback[messageID]?.entry = confirmed
                    if reactionIntents[messageID] == nil {
                        replaceMyReaction(confirmed, on: messageID, peerUserID: intent.storePeerID, me: me)
                    }
                case let .changedElsewhere(currentDTO):
                    // Only our own record on this very message can be that answer.
                    guard currentDTO.userId == me, currentDTO.messageId == messageID else {
                        throw APIError.decoding
                    }
                    // Our other device wrote first. What we changed since `base` goes on top of
                    // its set, so neither device's pick is lost.
                    let current = await openOwnReaction(currentDTO, me: me)
                    reactionRollback[messageID]?.entry = current
                    // A save whose answer was lost may have landed: when the record is exactly
                    // what it sent, it is ours, and what we changed since counts from there.
                    let landed = unanswered == current.emojis
                    unanswered = nil
                    let wanted = reactionIntents[messageID]?.emojis ?? intent.emojis
                    let merged = ReactionMerge.rebased(
                        wanted,
                        from: landed ? current.emojis : (base?.emojis ?? []),
                        onto: current.emojis,
                        limit: reactionLimit
                    )
                    rebases += 1
                    if merged == current.emojis || rebases > Self.maxReactionRebases {
                        reactionIntents[messageID] = nil
                        replaceMyReaction(current, on: messageID, peerUserID: intent.storePeerID, me: me)
                        if merged != current.emojis {
                            reactionFailure = ReactionFailure(messageID: messageID, message: "Couldn't save your reaction.")
                        }
                    } else {
                        reactionIntents[messageID] = ReactionIntent(storePeerID: intent.storePeerID, emojis: merged)
                        replaceMyReaction(
                            MessageReaction(userID: me, emojis: merged, seq: current.seq, pending: true),
                            on: messageID,
                            peerUserID: intent.storePeerID,
                            me: me
                        )
                    }
                }
            } catch {
                // Signed out meanwhile (`cancelReactionWork`): nothing to put back, nobody to tell.
                if Task.isCancelled { return }
                unanswered = intent.emojis
                // A newer choice is queued; it tries again with its own request.
                if reactionIntents[messageID] != nil { continue }
                replaceMyReaction(
                    reactionRollback[messageID]?.entry,
                    on: messageID,
                    peerUserID: intent.storePeerID,
                    me: me
                )
                if let cursor = reactionRollback[messageID]?.cursor,
                   let now = reactionCursors()[intent.storePeerID], cursor < now
                {
                    saveReactionCursor(cursor, for: intent.storePeerID)
                }
                reactionFailure = ReactionFailure(
                    messageID: messageID,
                    message: connectivity.isOnline
                        ? "Couldn't save your reaction."
                        : "You're offline. Your reaction wasn't saved."
                )
            }
        }
        guard !Task.isCancelled else { return }
        reactionSendTasks[messageID] = nil
        reactionRollback[messageID] = nil
        if let storePeerID { scheduleReactionPersist(storePeerID) }
    }

    /// Writes `intent` built on `base`, our record as last confirmed.
    private func sendReaction(
        _ intent: ReactionIntent,
        base: MessageReaction?,
        messageID: UUID
    ) async throws -> MessagesService.ReactionWriteResult {
        guard connectivity.isOnline,
              let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else { throw APIError.transport("offline") }
        // A removal is "none": base_seq 0 matches a removal row whatever its seq (after a 204 we
        // don't know it), and a live record there is still a conflict.
        let baseSeq = base.flatMap { $0.isLive ? $0.seq : nil } ?? 0
        guard !intent.emojis.isEmpty else {
            return try await messagesService.deleteReaction(messageID: messageID, baseSeq: baseSeq, token: token)
        }
        let plaintext = try JSONEncoder().encode(MessageReactionPayload.make(intent.emojis, for: messageID))
        let peerPublic = NotesIdentity.isNotes(intent.storePeerID)
            ? material.identityPublicKeyData
            : try await peerIdentityForSending(peerUserID: intent.storePeerID, token: token)
        // v2 on purpose: a reaction is overwritten in place, so ratchet steps would be lost, and
        // every device must be able to open it at any time (docs/architecture.md).
        let sealed = try MessageCrypto.seal(
            plaintext: plaintext,
            toPeerIdentityPublicKey: peerPublic,
            ourPrivateKey: material.agreementPrivateKey,
            ourIdentityPublicKey: material.identityPublicKeyData
        )
        // Only an emoji the base lacked is news for the message's author; taking one back isn't.
        let baseEmojis = base?.emojis ?? []
        return try await messagesService.putReaction(
            messageID: messageID,
            ciphertext: sealed,
            baseSeq: baseSeq,
            added: intent.emojis.contains { !baseEmojis.contains($0) },
            token: token
        )
    }

    /// Our own record as a `409` returned it; a removal, or one that does not open, is none.
    private func openOwnReaction(_ dto: ReactionDTO, me: UUID) async -> MessageReaction {
        guard let token = sessionController?.bearerToken,
              let material = cryptoController?.material
        else { return MessageReaction(userID: me, emojis: [], seq: dto.seq) }
        // Ours opens with our own key: nothing to fetch, so nothing to wait for.
        return (try? await openReaction(dto, held: [], me: me, material: material, token: token))
            ?? MessageReaction(userID: me, emojis: [], seq: dto.seq)
    }

    /// Stops our reaction saves and their batched thread writes: the account is signing out.
    private func cancelReactionWork() {
        reactionSendTasks.values.forEach { $0.cancel() }
        reactionSendTasks.removeAll()
        reactionIntents.removeAll()
        reactionRollback.removeAll()
        reactionPersistTasks.values.forEach { $0.cancel() }
        reactionPersistTasks.removeAll()
        reactionCatchUpFloors.removeAll()
        conversationsRefreshSoon?.cancel()
        conversationsRefreshSoon = nil
        reactionFailure = nil
    }

    /// What goes to disk: our unconfirmed reaction swapped for the one the server last confirmed.
    /// Saved as if confirmed, a pending set would outlive a failed save — after a relaunch the
    /// next page lists our real record at the same `seq`, and the stale set would look current.
    private func settledReactions(_ messages: [ChatMessage]) -> [ChatMessage] {
        guard !reactionRollback.isEmpty, let me = sessionController?.userID else { return messages }
        return messages.map { message in
            guard let rollback = reactionRollback[message.id],
                  message.reactions.contains(where: { $0.userID == me && $0.pending })
            else { return message }
            var settled = message
            settled.reactions = ReactionMerge.replacing(me, with: rollback.entry, in: message.reactions)
            return settled
        }
    }

    /// Changes whenever a reaction in the chat does — a tap, the other side, our other device —
    /// and not when history loads, so the thread animates chips and not rows scrolling in.
    func reactionRevision(for peerUserID: UUID) -> Int {
        reactionRevisions[peerUserID] ?? 0
    }

    private func noteReactionsChanged(_ peerUserID: UUID) {
        reactionRevisions[peerUserID, default: 0] &+= 1
    }

    private func replaceMyReaction(_ entry: MessageReaction?, on messageID: UUID, peerUserID: UUID, me: UUID) {
        guard var thread = threads[peerUserID],
              let index = thread.firstIndex(where: { $0.id == messageID }),
              !thread[index].deleted
        else { return }
        let updated = ReactionMerge.replacing(me, with: entry, in: thread[index].reactions)
        guard updated != thread[index].reactions else { return }
        thread[index].reactions = updated
        threads[peerUserID] = thread
        noteReactionsChanged(peerUserID)
    }

    /// Opens a page's records for one message. One whose sender's key is out of reach right
    /// now is left out, and its `seq` comes back so catch-up can return for it.
    private func openReactions(
        _ dtos: [ReactionDTO],
        held: [MessageReaction],
        me: UUID,
        material: IdentityKeyMaterial,
        token: String
    ) async -> (reactions: [MessageReaction], unopened: Int64?) {
        var result: [MessageReaction] = []
        var unopened: Int64?
        result.reserveCapacity(dtos.count)
        for dto in dtos {
            do {
                result.append(try await openReaction(dto, held: held, me: me, material: material, token: token))
            } catch {
                unopened = min(unopened ?? dto.seq, dto.seq)
                // Keep what we show until catch-up brings the newer record: left out, the page
                // would read as that person having taken their reaction back.
                if let shown = held.first(where: { $0.userID == dto.userId && !$0.pending }) {
                    result.append(shown)
                }
            }
        }
        return (result, unopened)
    }

    /// Opens one sealed record. A record we already hold at the same `seq` is reused instead of
    /// decrypted again — ours too: an entry of ours that isn't pending is the record at its
    /// `seq`, since a pending one is never saved as confirmed (`settledReactions`). One that
    /// does not open counts as no reaction.
    ///
    /// Throws only when the sender's key is out of reach right now (offline, the server
    /// struggling): that is no verdict on the record, so the caller must come back for it
    /// rather than record a removal the cursor would then move past.
    private func openReaction(
        _ dto: ReactionDTO,
        held: [MessageReaction],
        me: UUID,
        material: IdentityKeyMaterial,
        token: String
    ) async throws -> MessageReaction {
        let removed = MessageReaction(userID: dto.userId, emojis: [], seq: dto.seq)
        guard let ciphertext = dto.ciphertext else { return removed }
        if let known = held.first(where: { $0.userID == dto.userId && $0.seq == dto.seq && !$0.pending }) {
            return known
        }
        guard let envelope = Data(base64Encoded: ciphertext) else { return removed }
        let senderPublic: Data
        if dto.userId == me {
            senderPublic = material.identityPublicKeyData
        } else {
            do {
                senderPublic = try await resolvePeerIdentityPublicKey(peerUserID: dto.userId, token: token)
            } catch let error where Self.isTransient(error) {
                throw error
            } catch {
                return removed
            }
        }
        do {
            // Tagged v2 only: every build that writes reactions tags its boxes. Our own boxes
            // are sealed from and to our identity.
            let plaintext = try MessageCrypto.openTagged(
                envelopeData: envelope,
                with: material.agreementPrivateKey,
                ourIdentityPublicKey: material.identityPublicKeyData,
                senderIdentityPublicKey: senderPublic,
                as: dto.userId == me ? .sender : .recipient
            )
            let emojis = MessageReactionPayload.parse(plaintext, for: dto.messageId) ?? []
            return MessageReaction(userID: dto.userId, emojis: emojis, seq: dto.seq)
        } catch {
            return removed
        }
    }

    /// No answer yet rather than a "no": offline, cancelled, the server struggling or asking
    /// us to slow down, or refusing this build until it is updated (`426 UPDATE_REQUIRED`).
    private static func isTransient(_ error: Error) -> Bool {
        if error is CancellationError || error is URLError { return true }
        if (error as? APIError)?.isUpdateRequired == true { return true }
        // The sender's pin can't be read on a locked phone: no verdict on the record.
        if error as? PeerIdentityError == .unavailable { return true }
        switch error as? APIError {
        case .transport: return true
        case let .server(_, _, statusCode, _): return statusCode >= 500 || statusCode == 429
        default: return false
        }
    }

    /// Opens changes (WebSocket, catch-up) and applies them to the messages this device holds;
    /// a change for a message it does not hold waits for that message's history page. Throws,
    /// applying nothing, when a sender's key is out of reach: the caller must not move past it.
    ///
    /// - Returns: The lowest `seq` left alone because our own save for that message is still in
    ///   flight: if that save never answers (the app killed), catch-up must see it again.
    /// Agent: One id → index map per call (catch-up can bring hundreds of changes against a
    /// thread of thousands); the save is batched (`scheduleReactionPersist`).
    @discardableResult
    private func applyReactionChanges(_ dtos: [ReactionDTO], storePeerID: UUID) async throws -> Int64? {
        guard let me = sessionController?.userID,
              let token = sessionController?.bearerToken,
              let material = cryptoController?.material,
              let held = threads[storePeerID]
        else { return nil }
        let heldByID = Dictionary(held.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Only the two people in this chat react in it (in Notes, only us).
        let reactors: Set<UUID> = NotesIdentity.isNotes(storePeerID) ? [me] : [me, storePeerID]
        // Decrypt first, then apply to the thread as it is by then (it may have moved on).
        var opened: [(messageID: UUID, entry: MessageReaction)] = []
        for dto in dtos where reactors.contains(dto.userId) {
            guard let message = heldByID[dto.messageId], !message.deleted else { continue }
            let entry = try await openReaction(dto, held: message.reactions, me: me, material: material, token: token)
            opened.append((dto.messageId, entry))
        }
        guard !opened.isEmpty, var thread = threads[storePeerID] else { return nil }
        var indexByID: [UUID: Int] = [:]
        for (index, message) in thread.enumerated() where indexByID[message.id] == nil {
            indexByID[message.id] = index
        }
        var changed = false
        var skippedPending: Int64?
        for (messageID, entry) in opened {
            guard let index = indexByID[messageID], !thread[index].deleted else { continue }
            if thread[index].reactions.contains(where: { $0.userID == entry.userID && $0.pending }) {
                skippedPending = min(skippedPending ?? entry.seq, entry.seq)
                continue
            }
            guard let updated = ReactionMerge.apply(entry, to: thread[index].reactions) else { continue }
            thread[index].reactions = updated
            changed = true
        }
        guard changed else { return skippedPending }
        threads[storePeerID] = thread
        noteReactionsChanged(storePeerID)
        scheduleReactionPersist(storePeerID)
        return skippedPending
    }

    /// WS `message.reaction` from the peer or one of our other devices.
    ///
    /// Agent: Never moves the catch-up cursor: an event dropped from the socket queue must still
    /// come back through catch-up, and re-applying one is harmless (same `seq`).
    private func handleReactionEvent(_ json: [String: Any]) {
        guard let body = json["reaction"],
              let data = try? JSONSerialization.data(withJSONObject: body),
              let dto = try? JSONDecoder.api.decode(ReactionDTO.self, from: data)
        else { return }
        let conversationID = (json["conversation_id"] as? String).flatMap(UUID.init(uuidString:))
        let senderID = (json["message_sender_id"] as? String).flatMap(UUID.init(uuidString:))
        let added = (json["added"] as? Bool) ?? true
        // The conversation names the chat directly; Notes (not in the list) falls back to a scan.
        let storePeerID = conversationID.flatMap { id in conversations.first(where: { $0.id == id })?.peer.id }
            ?? peerID(forMessage: dto.messageId)
        Task {
            // A sender's key out of reach: catch-up brings the change back.
            if let storePeerID {
                _ = try? await applyReactionChanges([dto], storePeerID: storePeerID)
            }
            noteReactionActivity(dto, storePeerID: storePeerID, messageSenderID: senderID, added: added)
        }
    }

    /// The other side reacted to (or took back a reaction on) one of our messages: the open chat
    /// marks it seen, any other chat's heart badge is re-read from the server. Taking back one
    /// emoji of several is no news; a whole removal may still lower the server's count.
    private func noteReactionActivity(
        _ dto: ReactionDTO,
        storePeerID: UUID?,
        messageSenderID: UUID?,
        added: Bool
    ) {
        guard let me = sessionController?.userID,
              dto.userId != me,
              messageSenderID == nil || messageSenderID == me,
              added || dto.ciphertext == nil
        else { return }
        if added, dto.ciphertext != nil, let storePeerID, NotesPolicy.policy(for: storePeerID).allowsReactions {
            NotificationsController.shared.announce(
                kind: .reaction,
                peerUserID: storePeerID,
                username: username(for: storePeerID),
                conversationID: conversations.first(where: { $0.peer.id == storePeerID })?.id,
                text: nil,
                muted: isMuted(storePeerID)
            )
        }
        if let storePeerID, storePeerID == activePeerID {
            guard added else { return }
            if let index = conversations.firstIndex(where: { $0.peer.id == storePeerID }),
               (conversations[index].reactionSeq ?? 0) < dto.seq
            {
                conversations[index].reactionSeq = dto.seq
            }
            markReactionsSeen(peerUserID: storePeerID, upTo: dto.seq)
        } else {
            refreshConversationsSoon()
        }
    }

    /// Another of our devices marked a chat's reactions seen.
    private func handleReactionsSeenEvent(_ json: [String: Any]) {
        guard let peerString = json["peer_user_id"] as? String,
              let peer = UUID(uuidString: peerString),
              let seen = (json["seen_seq"] as? NSNumber)?.int64Value
        else { return }
        reactionsSeenLocally[peer] = max(reactionsSeenLocally[peer] ?? 0, seen)
        let before = conversations
        conversations = applyingLocalReactionSeen(conversations)
        if conversations == before { refreshConversationsSoon() }
    }

    /// A chat has a heart badge: the other side reacted to our messages since we last looked.
    /// The open chat never shows one — it is being looked at.
    func hasUnseenReactions(for peerUserID: UUID) -> Bool {
        guard activePeerID != peerUserID else { return false }
        return hasPendingUnseenReactions(peerUserID)
    }

    private func hasPendingUnseenReactions(_ peerUserID: UUID) -> Bool {
        (conversations.first(where: { $0.peer.id == peerUserID })?.unseenReactions ?? 0) > 0
    }

    /// Clears the chat's heart badge here and asks the server to clear it everywhere.
    ///
    /// Agent: `upTo` defaults to the chat's latest known seq (the list's, or the catch-up cursor,
    /// whichever is further); the server clamps it and never moves it backwards.
    private func markReactionsSeen(peerUserID: UUID, upTo: Int64? = nil) {
        guard NotesPolicy.policy(for: peerUserID).allowsReactions, let token = sessionController?.bearerToken else { return }
        let listed = conversations.first(where: { $0.peer.id == peerUserID })?.reactionSeq ?? 0
        let seq = max(upTo ?? 0, listed, reactionCursors()[peerUserID] ?? 0)
        guard seq > 0 else { return }
        reactionsSeenLocally[peerUserID] = max(reactionsSeenLocally[peerUserID] ?? 0, seq)
        let cleared = applyingLocalReactionSeen(conversations)
        if cleared != conversations { conversations = cleared }
        let service = messagesService
        Task { [weak self] in
            do {
                try await service.markReactionsSeen(peerUserID: peerUserID, upToSeq: seq, token: token)
            } catch {
                // Not saved: forget the local mark, so the next list shows the badge again and
                // the next open of the chat tries again.
                guard let self, self.reactionsSeenLocally[peerUserID] == seq else { return }
                self.reactionsSeenLocally[peerUserID] = nil
            }
        }
    }

    /// Zeroes badges this device already marked seen, for a list that may predate the seen call.
    private func applyingLocalReactionSeen(_ list: [ConversationItemDTO]) -> [ConversationItemDTO] {
        guard !reactionsSeenLocally.isEmpty else { return list }
        return list.map { item in
            guard let seen = reactionsSeenLocally[item.peer.id],
                  (item.unseenReactions ?? 0) > 0,
                  (item.reactionSeq ?? 0) <= seen
            else { return item }
            var copy = item
            copy.unseenReactions = 0
            return copy
        }
    }

    // MARK: - Unread counts, read markers, mutes

    /// Reads and mutes this device did that a racing list may not show yet.
    private func applyingLocalChatState(_ list: [ConversationItemDTO]) -> [ConversationItemDTO] {
        guard !readThrough.isEmpty || !pendingMutes.isEmpty else { return list }
        return list.map { item in
            var copy = item
            if let readTo = readThrough[item.peer.id],
               (item.unreadCount ?? 0) > 0,
               (item.lastMessageAt ?? item.createdAt) <= readTo
            {
                copy.unreadCount = 0
            }
            if let pending = pendingMutes[item.peer.id] {
                copy.mute = pending
            }
            return copy
        }
    }

    /// The chat is on screen and the app in front: what arrives in it is read. A chat left open
    /// while the app is in the background (a call keeps it running) is not being read.
    private func isReading(_ peerUserID: UUID) -> Bool {
        peerUserID == activePeerID && UIApplication.shared.applicationState == .active
    }

    /// The server's counts win (they include reads on our other devices); the chat being read
    /// has none, and one the server still counts is read now. A chat the list no longer has
    /// (deleted or cleared elsewhere) counts nothing.
    private func adoptServerUnreadCounts(_ list: [ConversationItemDTO]) {
        // An older server sends no counts: the local ones stay.
        guard list.isEmpty || list.contains(where: { $0.unreadCount != nil }) else { return }
        var next = unreadCountByPeer.filter { !NotesPolicy.policy(for: $0.key).countsUnread }
        for item in list {
            let count = item.unreadCount ?? 0
            if isReading(item.peer.id) {
                next[item.peer.id] = 0
                if count > 0 { didReadChat(item.peer.id) }
            } else {
                next[item.peer.id] = count
            }
        }
        if next != unreadCountByPeer { unreadCountByPeer = next }
        updateBadge()
    }

    /// The chat was read on this device: its notifications close, and the server moves the read
    /// marker (clearing it on our other devices and sending the peer receipts).
    private func didReadChat(_ peerUserID: UUID) {
        guard NotesPolicy.policy(for: peerUserID).showsReceipts else { return }
        let conversation = conversations.first(where: { $0.peer.id == peerUserID })
        markReadLocally(peerUserID, conversationID: conversation?.id, through: conversation?.lastMessageAt)
        if chatReadTasks[peerUserID] != nil {
            chatReadsQueued.insert(peerUserID)
            return
        }
        sendChatRead(peerUserID)
    }

    private func sendChatRead(_ peerUserID: UUID) {
        guard let token = sessionController?.bearerToken else { return }
        chatReadTasks[peerUserID] = Task { [weak self] in
            // Coalesces the burst of calls a chat opening makes (list, thread load, arrivals).
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            // This request covers everything up to now; only a read while it is out needs another.
            self.chatReadsQueued.remove(peerUserID)
            let delivered = await self.postChatRead(peerUserID, token: token)
            guard !Task.isCancelled else { return }
            self.chatReadTasks[peerUserID] = nil
            // Kept read here meanwhile (`readThrough`): the next list sends it again.
            if delivered {
                self.chatReadRetries.remove(peerUserID)
            } else {
                self.chatReadRetries.insert(peerUserID)
            }
            if self.chatReadsQueued.remove(peerUserID) != nil {
                self.sendChatRead(peerUserID)
            }
        }
    }

    /// Tells the server a chat was read. False when the request did not get through.
    private func postChatRead(_ peerUserID: UUID, token: String) async -> Bool {
        guard serverKeepsReadMarkers else {
            // An older server: receipts up to the peer's newest message here.
            guard let last = threads[peerUserID]?.last(where: { !$0.isMine }) else { return true }
            return (try? await messagesService.markReadBulk(
                peerUserID: peerUserID,
                upToMessageID: last.id,
                token: token
            )) != nil
        }
        return (try? await notificationsService.markChatRead(peerUserID: peerUserID, token: token)) != nil
    }

    /// Zeroes a chat's count and closes its notifications, without asking the server (it knows:
    /// the read or the reply happened there, or is on its way).
    private func markReadLocally(_ peerUserID: UUID, conversationID: UUID?, through: Date?) {
        readThrough[peerUserID] = max(readThrough[peerUserID] ?? .distantPast, through ?? Date())
        if unreadCountByPeer[peerUserID] != 0 { unreadCountByPeer[peerUserID] = 0 }
        if let index = conversations.firstIndex(where: { $0.peer.id == peerUserID }),
           conversations[index].unreadCount != 0,
           conversations[index].unreadCount != nil
        {
            conversations[index].unreadCount = 0
        }
        if let conversationID {
            NotificationsController.shared.clearDelivered(conversationID: conversationID)
        }
        updateBadge()
    }

    /// Our other device read a chat.
    private func handleConversationReadEvent(_ json: [String: Any]) {
        guard let peerString = json["peer_user_id"] as? String,
              let peer = UUID(uuidString: peerString)
        else { return }
        let conversationID = (json["conversation_id"] as? String).flatMap(UUID.init(uuidString:))
        let readAt = (json["read_at"] as? String).flatMap { ISO8601DateFormatter.date(fromAPI: $0) }
        let left = (json["unread_count"] as? NSNumber)?.intValue ?? 0
        markReadLocally(peer, conversationID: conversationID, through: readAt)
        if left > 0, peer != activePeerID {
            unreadCountByPeer[peer] = left
            updateBadge()
        }
    }

    /// Our other device muted or unmuted a chat.
    private func handleConversationMuteEvent(_ json: [String: Any]) {
        guard let peerString = json["peer_user_id"] as? String,
              let peer = UUID(uuidString: peerString),
              let index = conversations.firstIndex(where: { $0.peer.id == peer })
        else { return }
        var mute: ChatMuteDTO?
        if let body = json["mute"] as? [String: Any] {
            // Whole seconds parse too (`date(fromAPI:)`): the server omits a zero fraction, and a
            // dropped `until` used to read as "until I turn it back on" (api-realtime §16).
            let until = (body["until"] as? String).flatMap { ISO8601DateFormatter.date(fromAPI: $0) }
            mute = ChatMuteDTO(until: until)
        }
        conversations[index].mute = mute
        updateBadge()
    }

    /// The chat's mute, while it lasts.
    func mute(for peerUserID: UUID) -> ChatMuteDTO? {
        let mute = pendingMutes[peerUserID] ?? conversations.first(where: { $0.peer.id == peerUserID })?.mute
        guard let mute, mute.isActive() else { return nil }
        return mute
    }

    func isMuted(_ peerUserID: UUID) -> Bool {
        mute(for: peerUserID) != nil
    }

    /// Mutes a chat on every device of ours. Returns an error message, or nil.
    func muteChat(peerUserID: UUID, duration: MuteDuration) async -> String? {
        await changeMute(peerUserID: peerUserID, to: duration)
    }

    func unmuteChat(peerUserID: UUID) async -> String? {
        await changeMute(peerUserID: peerUserID, to: nil)
    }

    /// Whether a chat can be muted: it has to exist (the lists are where mutes show).
    func canMute(_ peerUserID: UUID) -> Bool {
        NotesPolicy.policy(for: peerUserID).allowsMute && conversations.contains(where: { $0.peer.id == peerUserID })
    }

    private func changeMute(peerUserID: UUID, to duration: MuteDuration?) async -> String? {
        guard let token = sessionController?.bearerToken else { return "Not signed in." }
        guard canMute(peerUserID) else { return "A chat can be muted once it has messages." }
        let previous = conversations.first(where: { $0.peer.id == peerUserID })?.mute
        let optimistic: ChatMuteDTO? = duration.map { choice in
            ChatMuteDTO(until: choice.seconds.map { Date().addingTimeInterval(TimeInterval($0)) })
        }
        setPendingMute(peerUserID, optimistic)
        do {
            if let duration {
                let saved = try await notificationsService.mute(peerUserID: peerUserID, seconds: duration.seconds, token: token)
                setPendingMute(peerUserID, saved.mute)
            } else {
                try await notificationsService.unmute(peerUserID: peerUserID, token: token)
            }
        } catch {
            // Back to what it was: offline, the refresh below cannot say.
            pendingMutes[peerUserID] = nil
            if let index = conversations.firstIndex(where: { $0.peer.id == peerUserID }) {
                conversations[index].mute = previous
            }
            updateBadge()
            await refreshConversations(force: true)
            return SessionController.userMessage(for: error)
        }
        // Held until a list that includes it has surely landed — unless a newer change took over.
        let hold = UUID()
        pendingMuteHolds[peerUserID] = hold
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.pendingMuteHolds[peerUserID] == hold else { return }
            self.pendingMutes[peerUserID] = nil
            self.pendingMuteHolds[peerUserID] = nil
        }
        return nil
    }

    private func setPendingMute(_ peerUserID: UUID, _ mute: ChatMuteDTO?) {
        pendingMutes[peerUserID] = .some(mute)
        if let index = conversations.firstIndex(where: { $0.peer.id == peerUserID }),
           conversations[index].mute != mute
        {
            conversations[index].mute = mute
        }
        updateBadge()
    }

    /// Marks a chat read from its row's menu, without opening it.
    func markChatRead(peerUserID: UUID) {
        didReadChat(peerUserID)
    }

    /// Unread messages across chats (the tab bar and the app icon); muted chats only with
    /// `includeMuted`.
    func unreadTotal(includeMuted: Bool) -> Int {
        unreadCountByPeer.reduce(0) { sum, entry in
            guard NotesPolicy.policy(for: entry.key).countsUnread, includeMuted || !isMuted(entry.key) else { return sum }
            return sum + max(0, entry.value)
        }
    }

    /// The app icon's count, once the chats are loaded (a locked or empty state says nothing).
    func updateBadge() {
        guard hasLoadedChats else { return }
        let preferences = NotificationsController.shared.preferences
        NotificationsController.shared.setBadge(unreadTotal(includeMuted: preferences.badgeIncludesMuted))
    }

    /// Merges the book the account's devices share with this phone's names, and writes the union
    /// back when this phone knows names the book lacks. A write another device beat is read again
    /// and merged once more, so no device's names are lost. Offline, the names here still show.
    private func syncContactNameBook(owner: UUID, historyKey: SymmetricKey, contactIDs: Set<String>, token: String) async {
        for _ in 0 ..< 3 {
            do {
                let remote = try await contactsService.getContactNames(token: token)
                let remoteNames = ContactNameBook.open(remote.sealed, owner: owner, historyKey: historyKey) ?? [:]
                for (id, name) in remoteNames where contactIDs.contains(id) {
                    if let peer = UUID(uuidString: id), ContactNames.name(peer: peer, owner: owner) == nil {
                        ContactNames.remember(name, peer: peer, owner: owner)
                    }
                }
                let merged = remoteNames.merging(ContactNames.all(owner: owner)) { _, local in local }
                    .filter { contactIDs.contains($0.key) }
                if merged == remoteNames { return }
                let sealed = try ContactNameBook.seal(merged, owner: owner, historyKey: historyKey)
                _ = try await contactsService.putContactNames(sealed: sealed, version: remote.version, token: token)
                return
            } catch let APIError.server(code, _, _, _) where code == "VERSION_CONFLICT" {
                continue
            } catch {
                return
            }
        }
    }

    /// Opens the seals contacts made for us and publishes our name, sealed to each of them.
    private func applyContactNames(_ contacts: [ContactItemDTO]) async -> [ContactItemDTO] {
        guard let owner = sessionController?.userID else { return contacts }
        let still = Set(contacts.map(\.userId))
        for previous in self.contacts where still.contains(previous.userId) && previous.username != ContactNames.placeholder {
            ContactNames.remember(previous.username, peer: previous.userId, owner: owner)
        }
        ContactNames.retain(peers: contacts.map(\.userId), owner: owner)
        if let token = sessionController?.bearerToken,
           let material = cryptoController?.material {
            let username = sessionController?.username
            for contact in contacts {
                let peer = contact.userId
                do {
                    let theirPublic = try await peerIdentityForSending(peerUserID: peer, token: token)
                    if let sealed = contact.sealedName,
                       let opened = MessageCrypto.openContactName(
                           sealed,
                           ourPrivate: material.agreementPrivateKey,
                           senderIdentityPublic: theirPublic,
                           recipientIdentityPublic: material.identityPublicKeyData
                       ) {
                        ContactNames.remember(opened, peer: peer, owner: owner)
                    }
                    guard let username else { continue }
                    let fingerprint = UsernameHash.digest(username + "." + theirPublic.base64EncodedString())
                    if ContactNames.publishedFingerprint(peer: peer, owner: owner) == fingerprint { continue }
                    let sealed = try MessageCrypto.sealContactName(
                        username,
                        senderPrivate: material.agreementPrivateKey,
                        senderIdentityPublic: material.identityPublicKeyData,
                        recipientIdentityPublic: theirPublic
                    )
                    try await contactsService.putSealedName(userID: peer, sealed: sealed, token: token)
                    ContactNames.rememberPublished(fingerprint, peer: peer, owner: owner)
                } catch {
                    // No key yet, or a key change waiting to be trusted.
                }
            }
            await syncContactNameBook(
                owner: owner,
                historyKey: material.historyKey,
                contactIDs: Set(contacts.map { $0.userId.uuidString.lowercased() }),
                token: token
            )
        }
        let named = contacts.map { contact in
            ContactItemDTO(
                userId: contact.userId,
                username: contactName(
                    peer: contact.userId,
                    owner: owner,
                    shown: self.contacts.first(where: { $0.userId == contact.userId })?.username
                ),
                createdAt: contact.createdAt,
                sealedName: contact.sealedName
            )
        }
        let nextChats = conversations.map(namedConversation)
        if nextChats != conversations { conversations = nextChats }
        return named
    }

    /// A request is not a contact yet, so it carries no name.
    private func redactedRequest(_ request: ContactRequestDTO) -> ContactRequestDTO {
        ContactRequestDTO(
            id: request.id,
            fromUserId: request.fromUserId,
            toUserId: request.toUserId,
            status: request.status,
            createdAt: request.createdAt,
            respondedAt: request.respondedAt,
            user: request.user.map {
                UserCardDTO(id: $0.id, username: ContactNames.placeholder, shareCode: $0.shareCode)
            }
        )
    }

    /// The book's name for `peer`. While the chats are locked the sealed book reads nothing, and
    /// a poll that lands then keeps the name already shown instead of turning it into the
    /// placeholder. `shown` is looked up only then.
    private func contactName(peer: UUID, owner: UUID?, shown: @autoclosure () -> String?) -> String {
        if !ContactNames.isOpen, let held = shown() { return held }
        return ContactNames.display(peer: peer, owner: owner)
    }

    private func namedConversation(_ item: ConversationItemDTO) -> ConversationItemDTO {
        let owner = sessionController?.userID
        let name = item.peer.deleted
            ? "Deleted account"
            : contactName(
                peer: item.peer.id,
                owner: owner,
                shown: conversations.first(where: { $0.peer.id == item.peer.id })?.peer.username
            )
        return ConversationItemDTO(
            id: item.id,
            peer: ConversationPeerDTO(id: item.peer.id, username: name, deleted: item.peer.deleted),
            createdAt: item.createdAt,
            lastMessageAt: item.lastMessageAt,
            reactionSeq: item.reactionSeq,
            unseenReactions: item.unseenReactions,
            unreadCount: item.unreadCount,
            mute: item.mute
        )
    }

    /// Who a peer is, for a banner: the chat list, then contacts.
    private func username(for peerUserID: UUID) -> String? {
        conversations.first(where: { $0.peer.id == peerUserID })?.peer.username
            ?? contacts.first(where: { $0.userId == peerUserID })?.username
    }

    /// One conversations refresh for a burst of reaction events.
    private func refreshConversationsSoon() {
        guard conversationsRefreshSoon == nil else { return }
        conversationsRefreshSoon = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, !Task.isCancelled else { return }
            self.conversationsRefreshSoon = nil
            await self.refreshConversations(force: true)
        }
    }

    /// Batches the sealed thread save after reaction changes: rewriting a long thread per event
    /// is the expensive part, and events come in bursts.
    private func scheduleReactionPersist(_ peerID: UUID) {
        reactionPersistTasks[peerID]?.cancel()
        reactionPersistTasks[peerID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.reactionPersistTasks[peerID] = nil
            self.persistThread(peerID)
        }
    }

    private func flushReactionPersists() {
        let pending = reactionPersistTasks
        reactionPersistTasks = [:]
        for (peerID, task) in pending {
            task.cancel()
            persistThread(peerID)
        }
    }

    /// Empty (and not cached) while the file can't be read: catch-up then starts from zero,
    /// which re-applies but never loses anything.
    private func reactionCursors() -> [UUID: Int64] {
        if let reactionCursorCache { return reactionCursorCache }
        guard let loaded = local.reactionCursors(userID: sessionController?.userID) else { return [:] }
        reactionCursorCache = loaded
        return loaded
    }

    private func saveReactionCursor(_ seq: Int64, for storePeerID: UUID) {
        // Never write a map that wasn't read: it would reset every other chat's cursor.
        _ = reactionCursors()
        guard var cursors = reactionCursorCache, cursors[storePeerID] != seq else { return }
        cursors[storePeerID] = seq
        reactionCursorCache = cursors
        local.saveReactionCursors(cursors, userID: sessionController?.userID)
    }

    /// Brings reactions on messages this device already holds up to date after a refresh.
    ///
    /// Human: A history refresh only re-reads the newest page, so a reaction to an older message
    /// made while this device was away arrives here. A chat without a cursor starts from zero:
    /// the messages it holds from before reactions (or before this device first opened it) may
    /// have some.
    /// Agent: READS/WRITES reaction cursors; CALLS GET /conversations/{peer}/reactions.
    private func catchUpReactions(
        apiPeerID: UUID,
        storePeerID: UUID,
        newestSnapshot: Int64,
        token: String
    ) async {
        let start = reactionCursors()[storePeerID] ?? 0
        guard start < newestSnapshot else { return }
        // A page published while this runs brings messages whose changes it may have skipped
        // (not held yet); the cursor stops at the lowest such page's snapshot.
        reactionCatchUpFloors[storePeerID] = .max
        defer { reactionCatchUpFloors[storePeerID] = nil }
        var after = start
        var skippedPending: Int64?
        // A long absence is walked a few pages per refresh; the next one carries on.
        for _ in 0 ..< 5 {
            guard let response = try? await messagesService.reactionChanges(
                peerUserID: apiPeerID,
                afterSeq: after,
                token: token
            ) else { break }
            if !response.reactions.isEmpty {
                // A sender's key out of reach: stop before these, the next refresh retries them.
                do {
                    if let skipped = try await applyReactionChanges(response.reactions, storePeerID: storePeerID) {
                        skippedPending = min(skippedPending ?? skipped, skipped)
                    }
                } catch {
                    break
                }
            }
            after = response.nextSeq
            if !response.hasMore { break }
        }
        // A page that landed meanwhile may have moved the cursor back (see `publishHistoryPage`);
        // its lower value wins, or the change it went back for would be skipped again.
        var end = min(after, reactionCatchUpFloors[storePeerID] ?? after)
        // Nor past a change of ours left alone while our save of it was in flight.
        if let skippedPending { end = min(end, skippedPending - 1) }
        let current = reactionCursors()[storePeerID]
        if end > start, current == nil || current == start {
            saveReactionCursor(end, for: storePeerID)
        }
    }
}

extension MessagingController.ChatMessage {
    /// The bubble the thread draws. A deleted message is the text tombstone, even when
    /// `kind` still records that it was a photo, video, or voice note.
    var presentedKind: MessagingController.ChatMessageKind { deleted ? .text : kind }
}

// MARK: - Notes host

extension MessagingController: NotesThreadHost {
    var currentUserID: UUID? { sessionController?.userID }

    func messages(for key: UUID) -> [ChatMessage] {
        threads[key] ?? []
    }

    /// Writes only a real change (each write redraws the thread). An emptied thread other than
    /// Notes is dropped, so no ghost chat stays under my own id.
    func setMessages(_ messages: [ChatMessage], for key: UUID) {
        let next: [ChatMessage]? = messages.isEmpty && !NotesIdentity.isNotes(key) ? nil : messages
        if threads[key] != next { threads[key] = next }
    }

    func purgeLocalArtifacts(messageIDs: [UUID]) {
        purgeLocalMessageArtifacts(messageIDs: messageIDs)
    }

    func loadPendingNoteDeletes() -> Set<UUID>? {
        local.pendingNoteDeletes(userID: sessionController?.userID)
    }

    func savePendingNoteDeletes(_ ids: Set<UUID>) {
        local.savePendingNoteDeletes(ids, userID: sessionController?.userID)
    }

    /// `DELETE /messages/:id?scope=me`. A 404 means there is nothing left to delete. Failures
    /// are logged with the status only (never note content) and retried later by `NotesSync`.
    func deleteNoteOnServer(messageID: UUID) async -> Bool {
        guard connectivity.isOnline, let token = sessionController?.bearerToken else { return false }
        do {
            try await messagesService.delete(messageID: messageID, scope: .me, token: token)
            return true
        } catch let APIError.server(_, _, statusCode, _) where statusCode == 404 {
            return true
        } catch let APIError.server(code, _, statusCode, _) {
            Self.notesLog.error("Note server delete failed (\(statusCode, privacy: .public) \(code, privacy: .public)); will retry")
            return false
        } catch {
            Self.notesLog.error("Note server delete failed (network); will retry")
            return false
        }
    }

    /// Hands a sent note to `NotesSync`; one deleted while it was sending has its server copy
    /// deleted too (Notes have no one else, so `scope=me`). RETURNS whether the note was kept.
    ///
    /// Human: `adoptSent` saves the server id as a pending delete before this runs; a failed
    /// delete stays pending in the sealed store, hidden from history, and is retried when we
    /// reconnect and before the next Notes load.
    /// Agent: HTTP DELETE /messages/:id?scope=me (via `flushPendingDeletes`) only on false.
    @discardableResult
    private func adoptSentNote(_ sent: ChatMessage, optimisticID: UUID, conversationID: UUID?) async -> Bool {
        if notesSync.adoptSent(sent, optimisticID: optimisticID, conversationID: conversationID) {
            return true
        }
        await notesSync.flushPendingDeletes()
        return false
    }

    /// Notes sync diagnostics: statuses only, never note content or keys.
    private static let notesLog = Logger(subsystem: "de.corespace.shroud", category: "notes")
}
