import Foundation
import Testing
@testable import shroud

/// A media download stops at what its kind of message allows.
///
/// A contact chooses which blob a media message points at and the server stores blobs of up to
/// 2 GiB, so a "voice note" must not be able to pull gigabytes into memory when its chat opens.
///
/// Serialized: the stub transport is process-wide.
@Suite(.serialized)
struct MediaDownloadCapTests {
    private let base = URL(string: "https://chat.example.org/api/v1")!

    private func client() -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SizedBodyTransport.self]
        return APIClient(baseURL: base, session: URLSession(configuration: configuration))
    }

    @Test func aBodyOverTheCapIsRefused() async throws {
        SizedBodyTransport.bodyBytes = 2000
        await #expect(throws: APIError.mediaTooLarge) {
            _ = try await client().getRaw(path: "media/x/content", bearerToken: "t", maxBytes: 1000)
        }
    }

    @Test func aBodyAtTheCapIsReturned() async throws {
        SizedBodyTransport.bodyBytes = 1000
        let data = try await client().getRaw(path: "media/x/content", bearerToken: "t", maxBytes: 1000)
        #expect(data.count == 1000)
    }

    @Test func aRefusedDownloadIsNotRetriedAsIfTheServerWereDown() {
        guard case let .server(code, _, statusCode, _) = APIError.mediaTooLarge else {
            Issue.record("mediaTooLarge is a server-style refusal")
            return
        }
        #expect(code == "MEDIA_TOO_LARGE")
        #expect(statusCode == 413)
    }

    @Test func kindsThatLoadWithoutATapHaveSmallCeilings() {
        let mib = 1024 * 1024
        #expect(MediaDownloadLimit.voice.bytes == 64 * mib)
        #expect(MediaDownloadLimit.linkImage.bytes == 8 * mib)
        #expect(MediaDownloadLimit.image.bytes == 128 * mib)
        #expect(MediaDownloadLimit.video.bytes == VideoMedia.maxSealedBytes)
    }
}

/// Answers every request with 200 and `bodyBytes` zero bytes.
private nonisolated final class SizedBodyTransport: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var bodyBytes = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/octet-stream"]
              )
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(count: Self.bodyBytes))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
