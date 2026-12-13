import CryptoKit
import Foundation

/// Encrypted on-device message store: **roster** + **per-peer thread** sealed files.
///
/// Human: Offline chats stay available; each conversation is its own sealed file so one
/// new message does not rewrite every other chat.
///
/// Agent: Application Support `shroud/messages/{userId}/`.
/// - `roster.sealed` — conversations, contacts, requests, unread
/// - `threads/{peerId}.sealed` — `[StoredMessage]` for that peer
/// Migrates monolithic `snapshot.sealed` / `snapshot.json` once. Requires `historyKey`.
struct LocalMessageStore: Sendable {
    static let retentionDays: Int = 90
    nonisolated static let notesPeerID = NotesIdentity.storeKey

    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    // MARK: - Models

    /// Full in-memory picture (used for prune / tests / migration).
    nonisolated struct Snapshot: Codable, Equatable, Sendable {
        var version: Int = 2
        var conversations: [CachedConversation] = []
        var contacts: [CachedContact] = []
        var incomingRequests: [CachedContactRequest] = []
        /// peerUserID.uuidString.lowercased() → messages (oldest first)
        var threads: [String: [StoredMessage]] = [:]
        var unreadByPeer: [String: Int] = [:]
        var updatedAt: Date = Date()
    }

    nonisolated struct Roster: Codable, Equatable, Sendable {
        var version: Int = 1
        var conversations: [CachedConversation] = []
        var contacts: [CachedContact] = []
        var incomingRequests: [CachedContactRequest] = []
        var unreadByPeer: [String: Int] = [:]
        var updatedAt: Date = Date()
    }

    nonisolated struct ThreadFile: Codable, Equatable, Sendable {
        var version: Int = 1
        var peerID: UUID
        var messages: [StoredMessage] = []
        var updatedAt: Date = Date()
    }

    nonisolated struct CachedConversation: Codable, Equatable, Sendable {
        let id: UUID
        let peerID: UUID
        let peerUsername: String
        let createdAt: Date
        let lastMessageAt: Date?
        /// Optional so rosters written before reactions still decode.
        var reactionSeq: Int64?
        var unseenReactions: Int?
    }

    nonisolated struct CachedContact: Codable, Equatable, Sendable {
        let userId: UUID
        let username: String
        let createdAt: Date
    }

    nonisolated struct CachedContactRequest: Codable, Equatable, Sendable {
        let id: UUID
        let fromUserId: UUID
        let toUserId: UUID
        let status: String
        let createdAt: Date
        let respondedAt: Date?
        let username: String?
    }

    /// Message row without large media blobs (those live in `LocalMediaCache`).
    nonisolated struct StoredMessage: Codable, Equatable, Sendable {
        let id: UUID
        let peerUserID: UUID
        let senderUserID: UUID
        let text: String
        let createdAt: Date
        let isMine: Bool
        let deleted: Bool
        var receipt: String
        var kind: String
        var mediaObjectId: UUID?
        var imageWidth: Int?
        var imageHeight: Int?
        var voiceDurationMs: Int?
        var voiceWaveform: [UInt8]?
        var transcript: String?
        var sendError: String?
        var pendingSync: Bool?
        /// Quote carried by a reply. Optional so thread files written before replies existed
        /// still decode (synthesized `Decodable` skips a missing optional).
        var replyTo: MessageReplyReference?
        /// Link preview (thumbnail included). Optional for the same reason as `replyTo`; its
        /// large image, if any, lives in `LocalMediaCache` like a photo.
        var linkPreview: LinkPreview?
        /// Reactions, removals included. Optional like `replyTo`.
        var reactions: [MessageReaction]?
        /// Server `created_at`. Optional so threads saved before history cursors kept it still decode.
        var createdAtWire: String? = nil
        /// A file message's cleaned name. Optional like `replyTo`; the blob itself lives in
        /// `LocalFileStore` and is never read here.
        var fileName: String? = nil
        /// A PDF's page count (`pg`). Optional like `fileName`.
        var filePageCount: Int? = nil
        /// An audio file's cleaned title and artist tags (`ti`, `ar`). Optional like `fileName`;
        /// its duration is `voiceDurationMs`.
        var fileTitle: String? = nil
        var fileArtist: String? = nil
        /// A voice note's place in a take (`tk`, `tp`, `tn`). Optional like `fileName`: a note
        /// waiting for a retry must still know its place after a restart.
        var voiceTake: VoiceTakePlace? = nil
        /// A note's `"n"` data (`NoteCodec`). Optional like `fileName`: rows written before it,
        /// and every row that is not a note with data, decode without it.
        var note: [String: NoteValue]? = nil

        @MainActor
        static func from(_ message: MessagingController.ChatMessage) -> StoredMessage {
            StoredMessage(
                id: message.id,
                peerUserID: message.peerUserID,
                senderUserID: message.senderUserID,
                text: message.text,
                createdAt: message.createdAt,
                isMine: message.isMine,
                deleted: message.deleted,
                receipt: message.receipt.storageKey,
                kind: message.kind.storageKey,
                mediaObjectId: message.mediaObjectId,
                imageWidth: message.imageWidth,
                imageHeight: message.imageHeight,
                voiceDurationMs: message.voiceDurationMs,
                voiceWaveform: message.voiceWaveform,
                transcript: message.transcript,
                sendError: message.sendError,
                pendingSync: message.pendingSync ? true : nil,
                replyTo: message.replyTo,
                linkPreview: message.linkPreview,
                reactions: message.reactions.isEmpty ? nil : message.reactions,
                createdAtWire: message.createdAtWire,
                fileName: message.fileName,
                filePageCount: message.filePageCount,
                fileTitle: message.fileTitle,
                fileArtist: message.fileArtist,
                voiceTake: message.voiceTake,
                note: message.note
            )
        }

        @MainActor
        func toChatMessage(
            media: LocalMediaCache,
            files: LocalFileStore = LocalFileStore(),
            historyKey: SymmetricKey
        ) -> MessagingController.ChatMessage {
            let kind = MessagingController.ChatMessageKind(storageKey: kind) ?? .text
            // A thread file written before the text-link rule may still hold a preview for a
            // link the text doesn't have; it is dropped like a newly received one (audit L14).
            let linkPreview = LinkPreview.ofText(self.linkPreview, in: text)
            var imageData: Data?
            var voiceData: Data?
            var videoData: Data?
            var fileStored = false
            switch kind {
            case .image:
                imageData = media.data(for: id, historyKey: historyKey)
            case .voice:
                voiceData = media.data(for: id, historyKey: historyKey)
            case .video:
                // Full video lives in the media cache; optional poster frame is not stored separately.
                videoData = media.data(for: id, historyKey: historyKey)
            case .text:
                // A link preview's large image is stored like a photo.
                if linkPreview != nil, mediaObjectId != nil {
                    imageData = media.data(for: id, historyKey: historyKey)
                }
            case .file:
                // Only whether the blob is here: a file is never loaded into memory.
                fileStored = files.hasBlob(id)
            }
            return MessagingController.ChatMessage(
                id: id,
                peerUserID: peerUserID,
                senderUserID: senderUserID,
                text: text,
                createdAt: createdAt,
                createdAtWire: createdAtWire,
                isMine: isMine,
                deleted: deleted,
                receipt: MessageReceiptStatus(storageKey: receipt) ?? .sent,
                kind: kind,
                mediaObjectId: mediaObjectId,
                imageWidth: imageWidth,
                imageHeight: imageHeight,
                imageData: imageData,
                voiceData: voiceData,
                videoData: videoData,
                voiceDurationMs: voiceDurationMs,
                voiceWaveform: voiceWaveform,
                transcript: transcript,
                sendError: sendError,
                pendingSync: pendingSync == true,
                replyTo: replyTo,
                linkPreview: linkPreview,
                reactions: reactions ?? [],
                fileName: fileName,
                fileStored: fileStored,
                filePageCount: filePageCount,
                fileTitle: fileTitle,
                fileArtist: fileArtist,
                voiceTake: kind == .voice ? voiceTake : nil,
                note: note
            )
        }
    }

    // MARK: - Paths

    private func directoryURL(for userID: UUID) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base
            .appendingPathComponent("shroud", isDirectory: true)
            .appendingPathComponent("messages", isDirectory: true)
            .appendingPathComponent(userID.uuidString.lowercased(), isDirectory: true)
        LocalDataProtection.prepareDirectory(dir)
        return dir
    }

    private func threadsDirectory(for userID: UUID) -> URL {
        let dir = directoryURL(for: userID).appendingPathComponent("threads", isDirectory: true)
        LocalDataProtection.prepareDirectory(dir)
        return dir
    }

    private func reactionCursorsURL(for userID: UUID) -> URL {
        directoryURL(for: userID).appendingPathComponent("reactions.sealed")
    }

    private func pendingNoteDeletesURL(for userID: UUID) -> URL {
        directoryURL(for: userID).appendingPathComponent("note-deletes.sealed")
    }

    private func rosterURL(for userID: UUID) -> URL {
        directoryURL(for: userID).appendingPathComponent("roster.sealed")
    }

    private func threadURL(peerID: UUID, userID: UUID) -> URL {
        threadsDirectory(for: userID)
            .appendingPathComponent(peerID.uuidString.lowercased() + ".sealed")
    }

    private func legacySnapshotSealedURL(for userID: UUID) -> URL {
        directoryURL(for: userID).appendingPathComponent("snapshot.sealed")
    }

    private func legacySnapshotPlainURL(for userID: UUID) -> URL {
        directoryURL(for: userID).appendingPathComponent("snapshot.json")
    }

    // MARK: - Public load / save

    /// Loads roster + all peer threads (migrates legacy snapshot if needed).
    func load(userID: UUID, historyKey: SymmetricKey) -> Snapshot? {
        migrateLegacySnapshotIfNeeded(userID: userID, historyKey: historyKey)

        guard let roster = loadRoster(userID: userID, historyKey: historyKey) else {
            // Empty install — still OK.
            return Snapshot()
        }

        var snapshot = Snapshot()
        snapshot.version = 2
        snapshot.conversations = roster.conversations
        snapshot.contacts = roster.contacts
        snapshot.incomingRequests = roster.incomingRequests
        snapshot.unreadByPeer = roster.unreadByPeer
        snapshot.updatedAt = roster.updatedAt

        let threadDir = threadsDirectory(for: userID)
        guard let files = try? fileManager.contentsOfDirectory(
            at: threadDir,
            includingPropertiesForKeys: nil
        ) else {
            return snapshot
        }

        for file in files where file.pathExtension == "sealed" {
            let name = file.deletingPathExtension().lastPathComponent
            guard let peerID = UUID(uuidString: name),
                  let messages = loadThread(peerID: peerID, userID: userID, historyKey: historyKey)
            else { continue }
            snapshot.threads[peerID.uuidString.lowercased()] = messages
        }
        return snapshot
    }

    /// Reaction catch-up cursors: peer id (lowercased) → highest `seq` already applied.
    ///
    /// Human: Its own small file, so moving a cursor never rewrites the roster; it lives in the
    /// user's directory and goes with it on sign-out.
    nonisolated struct ReactionCursors: Codable, Equatable, Sendable {
        var version: Int = 1
        var byPeer: [String: Int64] = [:]
    }

    /// Nil when the file exists but does not open; an empty set when there is none yet.
    func loadReactionCursors(userID: UUID, historyKey: SymmetricKey) -> ReactionCursors? {
        let url = reactionCursorsURL(for: userID)
        guard fileManager.fileExists(atPath: url.path) else { return ReactionCursors() }
        return decodeSealed(url, as: ReactionCursors.self, historyKey: historyKey)
    }

    func saveReactionCursors(_ cursors: ReactionCursors, userID: UUID, historyKey: SymmetricKey) {
        encodeSealed(cursors, to: reactionCursorsURL(for: userID), historyKey: historyKey)
    }

    /// Server ids of notes deleted on this device whose server copy is not deleted yet
    /// (`NotesSync`). Sealed like every other file here; ids only, never note content.
    nonisolated struct PendingNoteDeletes: Codable, Equatable, Sendable {
        var version: Int = 1
        var ids: [String] = []
    }

    /// Nil when the file exists but does not open; an empty set when there is none yet.
    func loadPendingNoteDeletes(userID: UUID, historyKey: SymmetricKey) -> PendingNoteDeletes? {
        let url = pendingNoteDeletesURL(for: userID)
        guard fileManager.fileExists(atPath: url.path) else { return PendingNoteDeletes() }
        return decodeSealed(url, as: PendingNoteDeletes.self, historyKey: historyKey)
    }

    func savePendingNoteDeletes(_ pending: PendingNoteDeletes, userID: UUID, historyKey: SymmetricKey) {
        encodeSealed(pending, to: pendingNoteDeletesURL(for: userID), historyKey: historyKey)
    }

    func loadRoster(userID: UUID, historyKey: SymmetricKey) -> Roster? {
        decodeSealed(rosterURL(for: userID), as: Roster.self, historyKey: historyKey)
    }

    func saveRoster(_ roster: Roster, userID: UUID, historyKey: SymmetricKey) {
        var copy = roster
        copy.updatedAt = Date()
        encodeSealed(copy, to: rosterURL(for: userID), historyKey: historyKey)
    }

    func loadThread(peerID: UUID, userID: UUID, historyKey: SymmetricKey) -> [StoredMessage]? {
        guard let file = decodeSealed(
            threadURL(peerID: peerID, userID: userID),
            as: ThreadFile.self,
            historyKey: historyKey
        ) else { return nil }
        return file.messages
    }

    /// Writes a single peer thread without touching other peers or the roster.
    func saveThread(
        peerID: UUID,
        messages: [StoredMessage],
        userID: UUID,
        historyKey: SymmetricKey
    ) {
        let file = ThreadFile(
            version: 1,
            peerID: peerID,
            messages: messages,
            updatedAt: Date()
        )
        encodeSealed(file, to: threadURL(peerID: peerID, userID: userID), historyKey: historyKey)
    }

    /// Persists a full snapshot as roster + per-peer files (drops removed peers from disk).
    func save(_ snapshot: Snapshot, userID: UUID, historyKey: SymmetricKey) {
        let roster = Roster(
            version: 1,
            conversations: snapshot.conversations,
            contacts: snapshot.contacts,
            incomingRequests: snapshot.incomingRequests,
            unreadByPeer: snapshot.unreadByPeer,
            updatedAt: Date()
        )
        saveRoster(roster, userID: userID, historyKey: historyKey)

        for (key, messages) in snapshot.threads {
            guard let peerID = UUID(uuidString: key) else { continue }
            saveThread(peerID: peerID, messages: messages, userID: userID, historyKey: historyKey)
        }
        removeThreads(notIn: Set(snapshot.threads.keys), userID: userID)
    }

    /// Removes thread files for peers no longer in the snapshot, and the legacy monolithic
    /// files once the split save has run.
    func removeThreads(notIn wantedPeers: Set<String>, userID: UUID) {
        let threadDir = threadsDirectory(for: userID)
        if let files = try? fileManager.contentsOfDirectory(
            at: threadDir,
            includingPropertiesForKeys: nil
        ) {
            for file in files where file.pathExtension == "sealed" {
                let name = file.deletingPathExtension().lastPathComponent
                if !wantedPeers.contains(name.lowercased()) {
                    try? fileManager.removeItem(at: file)
                }
            }
        }

        // Drop legacy monolithic files after successful split save.
        try? fileManager.removeItem(at: legacySnapshotSealedURL(for: userID))
        try? fileManager.removeItem(at: legacySnapshotPlainURL(for: userID))
    }

    func clear(userID: UUID) {
        try? fileManager.removeItem(at: directoryURL(for: userID))
    }

    func clearAll() {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base
            .appendingPathComponent("shroud", isDirectory: true)
            .appendingPathComponent("messages", isDirectory: true)
        try? fileManager.removeItem(at: dir)
    }

    // MARK: - Prune

    /// Returns a pruned snapshot and dropped message IDs (for media/plaintext cleanup).
    func prune(_ snapshot: Snapshot, now: Date = Date()) -> (Snapshot, [UUID]) {
        let cutoff = Calendar.current.date(
            byAdding: .day,
            value: -Self.retentionDays,
            to: now
        ) ?? now.addingTimeInterval(-TimeInterval(Self.retentionDays) * 86_400)

        var dropped: [UUID] = []
        var threads: [String: [StoredMessage]] = [:]
        for (key, messages) in snapshot.threads {
            // Kept whole when its chat is never pruned (Notes, `NotesPolicy`).
            if let peerID = UUID(uuidString: key), !NotesPolicy.policy(for: peerID).prunedByRetention {
                threads[key] = messages
                continue
            }
            let kept = messages.filter { message in
                if message.createdAt >= cutoff { return true }
                if message.pendingSync == true { return true }
                dropped.append(message.id)
                return false
            }
            if !kept.isEmpty {
                threads[key] = kept
            }
        }

        var copy = snapshot
        copy.threads = threads
        copy.conversations = snapshot.conversations.filter { conv in
            let peerKey = conv.peerID.uuidString.lowercased()
            if threads[peerKey] != nil { return true }
            if let last = conv.lastMessageAt { return last >= cutoff }
            return conv.createdAt >= cutoff
        }
        return (copy, dropped)
    }

    // MARK: - Migration

    /// One-shot: `snapshot.sealed` / `snapshot.json` → roster + per-peer thread files.
    private func migrateLegacySnapshotIfNeeded(userID: UUID, historyKey: SymmetricKey) {
        // Already on v2 layout?
        if fileManager.fileExists(atPath: rosterURL(for: userID).path) {
            return
        }

        var legacy: Snapshot?
        let sealedPath = legacySnapshotSealedURL(for: userID)
        if let sealed = try? Data(contentsOf: sealedPath),
           let plain = try? LocalHistoryCrypto.open(
               sealed,
               masterKey: historyKey,
               context: .messagesSnapshot
           ),
           let snap = try? JSONDecoder.localStore.decode(Snapshot.self, from: plain)
        {
            legacy = snap
        } else if let plain = try? Data(contentsOf: legacySnapshotPlainURL(for: userID)),
                  let snap = try? JSONDecoder.localStore.decode(Snapshot.self, from: plain)
        {
            legacy = snap
        }

        guard let snapshot = legacy else { return }
        save(snapshot, userID: userID, historyKey: historyKey)
    }

    // MARK: - Sealed I/O

    private func encodeSealed<T: Encodable>(
        _ value: T,
        to url: URL,
        historyKey: SymmetricKey
    ) {
        guard let plain = try? JSONEncoder.localStore.encode(value),
              let sealed = try? LocalHistoryCrypto.seal(
                  plain,
                  masterKey: historyKey,
                  context: .messagesSnapshot
              )
        else { return }
        try? sealed.write(to: url, options: .atomic)
        LocalDataProtection.lockDown(url: url)
    }

    private func decodeSealed<T: Decodable>(
        _ url: URL,
        as type: T.Type,
        historyKey: SymmetricKey
    ) -> T? {
        guard let sealed = try? Data(contentsOf: url),
              let plain = try? LocalHistoryCrypto.open(
                  sealed,
                  masterKey: historyKey,
                  context: .messagesSnapshot
              ),
              let value = try? JSONDecoder.localStore.decode(type, from: plain)
        else { return nil }
        return value
    }
}

// MARK: - DTO bridges

extension LocalMessageStore.CachedConversation {
    init(_ dto: ConversationItemDTO) {
        id = dto.id
        peerID = dto.peer.id
        peerUsername = dto.peer.username
        createdAt = dto.createdAt
        lastMessageAt = dto.lastMessageAt
        reactionSeq = dto.reactionSeq
        unseenReactions = dto.unseenReactions
    }

    func toDTO() -> ConversationItemDTO {
        ConversationItemDTO(
            id: id,
            peer: ConversationPeerDTO(id: peerID, username: peerUsername),
            createdAt: createdAt,
            lastMessageAt: lastMessageAt,
            reactionSeq: reactionSeq,
            unseenReactions: unseenReactions
        )
    }
}

extension LocalMessageStore.CachedContact {
    init(_ dto: ContactItemDTO) {
        userId = dto.userId
        username = dto.username
        createdAt = dto.createdAt
    }

    func toDTO() -> ContactItemDTO {
        ContactItemDTO(userId: userId, username: username, createdAt: createdAt)
    }
}

extension LocalMessageStore.CachedContactRequest {
    init(_ dto: ContactRequestDTO) {
        id = dto.id
        fromUserId = dto.fromUserId
        toUserId = dto.toUserId
        status = dto.status
        createdAt = dto.createdAt
        respondedAt = dto.respondedAt
        username = dto.user?.username
    }

    func toDTO() -> ContactRequestDTO {
        ContactRequestDTO(
            id: id,
            fromUserId: fromUserId,
            toUserId: toUserId,
            status: status,
            createdAt: createdAt,
            respondedAt: respondedAt,
            user: UserCardDTO(id: fromUserId, username: ContactNames.placeholder, shareCode: nil)
        )
    }
}

// MARK: - Kind / receipt storage keys

extension MessagingController.ChatMessageKind {
    var storageKey: String {
        switch self {
        case .text: "text"
        case .image: "image"
        case .voice: "voice"
        case .video: "video"
        case .file: "file"
        }
    }

    init?(storageKey: String) {
        switch storageKey {
        case "text": self = .text
        case "image": self = .image
        case "voice": self = .voice
        case "video": self = .video
        case "file": self = .file
        // Builds that had to-dos stored them as kind "todo"; they load as plain text.
        case "todo": self = .text
        default: return nil
        }
    }
}

extension MessageReceiptStatus {
    var storageKey: String {
        switch self {
        case .failed: "failed"
        case .sending: "sending"
        case .sent: "sent"
        case .delivered: "delivered"
        case .read: "read"
        }
    }

    init?(storageKey: String) {
        switch storageKey {
        case "failed": self = .failed
        case "sending": self = .sending
        case "sent": self = .sent
        case "delivered": self = .delivered
        case "read": self = .read
        default: return nil
        }
    }
}

// MARK: - Local JSON codec

extension JSONDecoder {
    static let localStore: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = ISO8601DateFormatter.localStoreFractional.date(from: string) {
                return date
            }
            if let date = ISO8601DateFormatter.localStore.date(from: string) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid date: \(string)"
            )
        }
        return decoder
    }()
}

extension JSONEncoder {
    static let localStore: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(ISO8601DateFormatter.localStoreFractional.string(from: date))
        }
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

private extension ISO8601DateFormatter {
    static let localStoreFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static let localStore: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}
