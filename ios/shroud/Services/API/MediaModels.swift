import Foundation

/// `POST /media/uploads` body.
struct CreateMediaUploadRequest: Encodable, Equatable, Sendable {
    let sizeBytes: Int64
    let contentType: String?

    enum CodingKeys: String, CodingKey {
        case sizeBytes = "size_bytes"
        case contentType = "content_type"
    }
}

/// `POST /media/uploads` response.
struct CreateMediaUploadResponse: Decodable, Equatable, Sendable {
    let mediaObjectId: UUID
    let uploadUrl: String
    let objectKey: String
    let expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case mediaObjectId = "media_object_id"
        case uploadUrl = "upload_url"
        case objectKey = "object_key"
        case expiresAt = "expires_at"
    }
}

/// `POST /media/:id/download` response.
struct MediaDownloadResponse: Decodable, Equatable, Sendable {
    let downloadUrl: String
    let expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case downloadUrl = "download_url"
        case expiresAt = "expires_at"
    }
}

/// Plaintext sealed inside the message ciphertext for `content_type = media`.
///
/// Human: The full blob stays on the server until the user taps download. A small JPEG
/// preview (`th`) rides in this payload so the bubble can show something Telegram-style
/// without fetching megabytes.
nonisolated struct MediaMessagePayload: Codable, Equatable, Sendable {
    /// `"image"` / `"voice"` / `"video"` / `"link"` / `"file"`.
    var t: String
    var mime: String
    /// Image/video width, or `0` for voice.
    var w: Int
    /// Image/video height, or `0` for voice.
    var h: Int
    /// Base64 AES-256 key for the uploaded blob.
    var k: String
    /// Optional caption (images/videos) or on-device transcript (voice).
    var c: String?
    /// Duration in milliseconds (voice / video / an audio file).
    var d: Int?
    /// Base64 amplitude envelope, one byte (0…255) per bar (voice only).
    /// Optional so payloads written before waveforms existed still decode.
    var wf: String?
    /// Base64 JPEG preview for the bubble (images/videos). Small enough to live in the envelope.
    var th: String?
    /// Full media plaintext size in bytes (for the download chip label).
    var s: Int?
    /// The message this one replies to, when it was sent from the reply composer.
    /// Optional so payloads sealed before replies existed still decode (see `MessageReplyReference`).
    var re: MessageReplyReference?
    /// Link preview metadata of a `t: "link"` message (the blob is its large image).
    var lp: LinkPreview? = nil
    /// File name of a `t: "file"` message, cleaned by the sender; receivers clean it again.
    var n: String? = nil
    /// Page count of a PDF file message, when the sender could read it (`docs/file-sharing.md` §10).
    var pg: Int? = nil
    /// Title tag of an audio file message (`docs/file-sharing.md` §11.2), as sent. The sender
    /// cleaned it; receivers clean it again (`AudioFileText.cleanTag`). The duration rides in `d`
    /// and the cover art in `th`.
    var ti: String? = nil
    /// Artist tag of an audio file message, like `ti`.
    var ar: String? = nil
    /// A voice note's place in a take of two or more notes (`tk`, `tp`, `tn`;
    /// `docs/voice-takes.md`). Nil for an ordinary note, which carries none of the three.
    var take: VoiceTakePlace? = nil
    /// The recipient (`SealedRecipient`, security audit M7): set when sealing, checked on open
    /// from the plaintext itself. `parse` does not read it back, so a parsed payload sealed again
    /// never carries an old recipient along.
    var to: UUID? = nil

    static let kindImage = "image"
    static let kindVoice = "voice"
    static let kindVideo = "video"
    /// A text message whose link preview has a large image.
    ///
    /// Human: The image is far too big for the 64 KiB envelope, so the message goes out as a
    /// media message and the preview image is its encrypted blob — the server can't tell it from
    /// a photo. `c` carries the full message text, `lp` the preview. A build that predates link
    /// previews reads `mime` and shows the picture as a photo with the text as its caption,
    /// which is the graceful fallback.
    static let kindLink = "link"
    /// A document, PDF, Office file, original image or video, or APK (`docs/file-sharing.md`).
    ///
    /// Human: The blob is SHRF1, not one AES-GCM box, so nothing that reads a photo or a video
    /// may ever get it. `t` is checked before the MIME sniffing old payloads rely on: an
    /// `image/png` file is a file, whatever its `mime` says.
    static let kindFile = "file"

    /// A shared file (see `kindFile`).
    var isFile: Bool { t == Self.kindFile }

    var isVoice: Bool {
        if t == Self.kindVoice { return true }
        if t == Self.kindImage || t == Self.kindVideo || t == Self.kindLink || isFile { return false }
        return mime.hasPrefix("audio/")
    }

    var isImage: Bool {
        if t == Self.kindImage { return true }
        if t == Self.kindVoice || t == Self.kindVideo || t == Self.kindLink || isFile { return false }
        return mime.hasPrefix("image/")
    }

    var isVideo: Bool {
        if t == Self.kindVideo { return true }
        if t == Self.kindImage || t == Self.kindVoice || t == Self.kindLink || isFile { return false }
        return mime.hasPrefix("video/")
    }

    /// A text message with a large link-preview image (see `kindLink`).
    var isLink: Bool {
        t == Self.kindLink && lp != nil
    }

    /// An audio file's duration (`d`, §11.2): only a positive one counts.
    var audioDurationMs: Int? {
        d.flatMap { $0 >= 1 ? $0 : nil }
    }

    /// Decoded preview JPEG, if present.
    var previewJPEG: Data? {
        guard let th, !th.isEmpty else { return nil }
        return Data(base64Encoded: th)
    }

    /// Wire JSON, matching the web client's `parseMediaPayload`.
    ///
    /// Human: `JSONDecoder` is not the same binary on iOS 26 and iOS 27. A payload one
    /// phone sealed can fail to decode on the other, and the chat then draws every media
    /// note as a photo. The web client only requires `t` and `k` strings and defaults the
    /// rest — we do the same with `JSONSerialization`, which has been stable.
    /// Agent: Production decode/encode of this type must go through `parse` / `encoded`.
    static func parse(_ data: Data) -> MediaMessagePayload? {
        var json = data
        if json.starts(with: [0xEF, 0xBB, 0xBF] as [UInt8]) {
            json = Data(json.dropFirst(3))
        }
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            guard let raw = String(data: json, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                raw.first == "{",
                let trimmed = raw.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: trimmed) as? [String: Any]
            else { return nil }
            return parse(object)
        }
        return parse(object)
    }

    /// Human: The largest `s` a payload may claim, 1 TiB: far above any upload a server takes, and
    /// far below where the blob-length sums built on it (`FileBlob.sealedSize`) leave `Int64`. A
    /// contact chooses this number, and Swift traps on overflow, so one message with a huge `s`
    /// would crash the app when its file is opened (security audit). A size outside the range is
    /// read as absent, as a missing one is.
    static let maxSize = 1 << 40

    static func parse(_ object: [String: Any]) -> MediaMessagePayload? {
        guard let t = string(object["t"]), !t.isEmpty,
              let k = string(object["k"]), !k.isEmpty
        else { return nil }
        return MediaMessagePayload(
            t: t,
            mime: string(object["mime"]) ?? "application/octet-stream",
            w: int(object["w"]) ?? 0,
            h: int(object["h"]) ?? 0,
            k: k,
            c: string(object["c"]),
            d: int(object["d"]),
            wf: string(object["wf"]),
            th: string(object["th"]),
            s: int(object["s"]).flatMap { (1...maxSize).contains($0) ? $0 : nil },
            re: (object["re"] as? [String: Any]).flatMap(MessageReplyReference.parse(wireObject:)),
            // Only a preview of one of the caption's own links counts (security audit L14).
            lp: LinkPreview.ofText(
                (object["lp"] as? [String: Any]).flatMap(LinkPreview.parse(wireObject:)),
                in: string(object["c"]) ?? ""
            ),
            n: rawString(object["n"]),
            pg: int(object["pg"]).flatMap { $0 >= 1 ? $0 : nil },
            ti: rawString(object["ti"]),
            ar: rawString(object["ar"]),
            // The sender's word: kept only when all three are well-formed, and read strictly,
            // not with the lenient `int` and the trimming `string` above (docs/voice-takes.md).
            take: VoiceTakePlace.read(tk: object["tk"], tp: object["tp"], tn: object["tn"])
        )
    }

    /// The payload of one voice note, before it is sealed.
    ///
    /// Human: `take` is the note's place when the recording ran on into further notes; an
    /// ordinary note has none. A retry builds the payload again from the stored message, so the
    /// place has to be handed in there too.
    @MainActor
    static func voiceNote(
        key: Data,
        durationMs: Int,
        waveform: [UInt8]?,
        transcript: String?,
        replyTo: MessageReplyReference?,
        take: VoiceTakePlace?,
        to peerUserID: UUID
    ) -> MediaMessagePayload {
        MediaMessagePayload(
            t: kindVoice,
            mime: "audio/mp4",
            w: 0,
            h: 0,
            k: key.base64EncodedString(),
            c: (transcript?.isEmpty == false) ? transcript : nil,
            d: durationMs,
            wf: waveform.flatMap(VoiceWaveform.encode),
            re: replyTo,
            take: take,
            // The recipient, sealed inside (security audit M7).
            to: peerUserID
        )
    }

    /// Stable object JSON (no pretty-print, omit nils) so iOS 26 and 27 seal the same bytes.
    func encoded() throws -> Data {
        var object: [String: Any] = [
            "t": t,
            "mime": mime,
            "w": w,
            "h": h,
            "k": k,
        ]
        if let c { object["c"] = c }
        if let d { object["d"] = d }
        if let wf { object["wf"] = wf }
        if let th { object["th"] = th }
        if let s { object["s"] = s }
        if let re { object["re"] = re.wireObject }
        if let lp { object["lp"] = lp.wireObject }
        if let n { object["n"] = n }
        if let pg { object["pg"] = pg }
        if let ti { object["ti"] = ti }
        if let ar { object["ar"] = ar }
        if let take {
            object["tk"] = take.id
            object["tp"] = take.part
            object["tn"] = take.count
        }
        if let to { object[SealedRecipient.key] = SealedRecipient.wire(to) }
        return try JSONSerialization.data(withJSONObject: object)
    }

    private static func string(_ value: Any?) -> String? {
        if value is NSNull { return nil }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    /// A string kept as sent: a file name's or a tag's spaces are its own (cleaning trims them).
    private static func rawString(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }

    private static func int(_ value: Any?) -> Int? {
        if value is NSNull { return nil }
        if let number = value as? NSNumber { return number.intValue }
        if let int = value as? Int { return int }
        if let double = value as? Double { return Int(double) }
        if let string = value as? String { return Int(string) }
        return nil
    }
}
