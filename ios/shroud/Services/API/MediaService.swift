import Foundation

/// The most sealed bytes each kind of media message may download into memory.
///
/// Human: A contact chooses which blob a message points at, and the server stores blobs of up to
/// 2 GiB. Voice notes and link-preview pictures load when their chat opens, without a tap, so
/// their ceilings sit well above anything a client sends and far below that; an app killed for
/// memory on every open of a chat was the alternative (security audit). The size a message
/// declares is not used: it is the sender's word.
nonisolated enum MediaDownloadLimit: Sendable {
    case voice
    case linkImage
    case image
    case video

    var bytes: Int {
        let mib = 1024 * 1024
        switch self {
        case .voice: return 64 * mib
        case .linkImage: return 8 * mib
        case .image: return 128 * mib
        case .video: return VideoMedia.maxSealedBytes
        }
    }
}

/// Media upload/download via the Shroud API (encrypted blobs stay behind Bearer auth).
struct MediaService: Sendable {
    private var client: APIClient { .makeConfiguredClient() }

    func createUpload(
        sizeBytes: Int,
        contentType: String = "application/octet-stream",
        token: String
    ) async throws -> CreateMediaUploadResponse {
        try await client.post(
            "media/uploads",
            body: CreateMediaUploadRequest(
                sizeBytes: Int64(sizeBytes),
                contentType: contentType
            ),
            as: CreateMediaUploadResponse.self,
            bearerToken: token
        )
    }

    func createDownload(mediaID: UUID, token: String) async throws -> MediaDownloadResponse {
        struct Empty: Encodable {}
        return try await client.post(
            "media/\(mediaID.uuidString.lowercased())/download",
            body: Empty(),
            as: MediaDownloadResponse.self,
            bearerToken: token
        )
    }

    /// PUT encrypted bytes to `media/{id}/content` (API, authenticated).
    ///
    /// `onProgress` (0…1) drives the outbound bubble's ring; omit it for fire-and-forget sends.
    func uploadContent(
        mediaID: UUID,
        data: Data,
        token: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        // Server limit is 2 GiB (encrypted blob). Fail early with a clear message.
        let maxBytes = VideoMedia.maxSealedBytes
        guard data.count <= maxBytes else {
            let mb = max(1, data.count / 1_048_576)
            throw APIError.server(
                code: "VALIDATION_ERROR",
                message: "This media is too large after encryption (\(mb) MB). Try a shorter video or lower photo quality.",
                statusCode: 400,
                reason: nil
            )
        }
        let path = "media/\(mediaID.uuidString.lowercased())/content"
        if let onProgress {
            try await client.putRaw(
                path: path,
                body: data,
                contentType: "application/octet-stream",
                bearerToken: token,
                onProgress: onProgress
            )
        } else {
            try await client.putRaw(
                path: path,
                body: data,
                contentType: "application/octet-stream",
                bearerToken: token
            )
        }
    }

    /// PUT a sealed file (SHRF1) to `media/{id}/content`, streamed from disk.
    ///
    /// Human: The content type stays `application/octet-stream`, so the server never learns
    /// that a blob is a PDF or an APK.
    func uploadContent(
        mediaID: UUID,
        fileURL: URL,
        token: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let size = FileBlob.fileSize(at: fileURL) ?? 0
        guard size > 0, size <= Int64(VideoMedia.maxSealedBytes) else {
            throw APIError.server(
                code: "VALIDATION_ERROR",
                message: "This file is too large to send.",
                statusCode: 400,
                reason: nil
            )
        }
        try await client.putFile(
            path: "media/\(mediaID.uuidString.lowercased())/content",
            fileURL: fileURL,
            contentType: "application/octet-stream",
            bearerToken: token,
            onProgress: onProgress
        )
    }

    /// GET a sealed file into a temporary file the caller then owns (moves or deletes).
    func downloadContentToFile(
        mediaID: UUID,
        token: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        try await client.downloadFile(
            path: "media/\(mediaID.uuidString.lowercased())/content",
            bearerToken: token,
            onProgress: onProgress
        )
    }

    /// GET encrypted bytes from `media/{id}/content` (API, authenticated), at most `limit` of
    /// them: a larger blob throws `APIError.mediaTooLarge` instead of filling memory.
    ///
    /// `onProgress` (0…1) drives the download ring on the media bubble.
    func downloadContent(
        mediaID: UUID,
        token: String,
        limit: MediaDownloadLimit,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Data {
        try await client.getRaw(
            path: "media/\(mediaID.uuidString.lowercased())/content",
            bearerToken: token,
            maxBytes: limit.bytes,
            onProgress: onProgress
        )
    }
}
