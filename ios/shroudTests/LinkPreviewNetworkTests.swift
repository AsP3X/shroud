import Foundation
import Network
import XCTest
@testable import shroud

/// The device check of security audit L17: link previews load, and the certificate check holds, on
/// whatever network the phone is on. It is meant for the paths a test Mac often lacks: IPv6 and NAT64.
///
/// Human: Off unless the run asks for it (`TEST_RUNNER_SHROUD_LINK_CHECK=1` on the `xcodebuild test`
/// command line), because it loads public web pages. Run it in the second app (`SHROUD_ID_SUFFIX`,
/// ios/README.md) with Wi-Fi off to use the carrier's network. A path the network does not have is
/// skipped, never passed.
/// Agent: HTTP GET to the public hosts named here only; prints their addresses and page titles.
/// Never touches the account, the Keychain or the Shroud server.
final class LinkPreviewNetworkTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SHROUD_LINK_CHECK"] == "1",
            "Set TEST_RUNNER_SHROUD_LINK_CHECK=1 to run the link preview network check."
        )
        print("LINK CHECK: network \(await Self.interface())")
    }

    func testPreviewsLoad() async throws {
        // github.com publishes no IPv6 address, so on an IPv6-only network it needs NAT64.
        for text in ["https://github.com/apple/swift", "https://en.wikipedia.org/wiki/Cat", "https://köln.de"] {
            let url = try XCTUnwrap(URL(string: text))
            do {
                let draft = try await LinkPreviewFetcher().fetchPreview(for: url)
                print("LINK CHECK: \(text) loaded: \(draft.preview.title ?? "no title")")
            } catch {
                XCTFail("\(text) did not load: \(error)")
            }
        }
    }

    /// An IPv6-only host through the whole fetcher, then every IPv6 address of a host on its own.
    func testIPv6() async throws {
        let host = "www.wikipedia.org"
        let addresses = (LinkPreviewFetcher.publicAddresses(of: host) ?? []).filter(Self.isRealIPv6)
        try XCTSkipIf(addresses.isEmpty, "This network has no IPv6.")
        try await check(addresses, host: host)
        let url = try XCTUnwrap(URL(string: "https://ipv6.google.com"))
        let draft = try await LinkPreviewFetcher().fetchPreview(for: url)
        print("LINK CHECK: IPv6-only host loaded: \(draft.preview.title ?? "no title")")
    }

    /// `64:ff9b::` addresses, which a NAT64 network answers for hosts that only have IPv4.
    func testNAT64() async throws {
        let host = "github.com"
        let addresses = (LinkPreviewFetcher.publicAddresses(of: host) ?? []).filter(Self.isNAT64)
        try XCTSkipIf(addresses.isEmpty, "This network has no NAT64 with the well-known prefix.")
        try await check(addresses, host: host)
    }

    // MARK: - Helpers

    /// Every address must connect as `host`, and be refused as a host it is not.
    private func check(_ addresses: [LinkPreviewFetcher.ResolvedAddress], host: String) async throws {
        for address in addresses {
            do {
                try await connect(address, serverName: host)
                print("LINK CHECK: \(host) \(address) connected")
            } catch {
                XCTFail("\(host) \(address) did not connect: \(error)")
                continue
            }
            do {
                try await connect(address, serverName: "example.com")
                XCTFail("\(address) was accepted as example.com")
            } catch let error as NWError {
                guard case .tls = error else { return XCTFail("\(address) failed, but not on its certificate: \(error)") }
                print("LINK CHECK: \(address) refused as example.com")
            }
        }
    }

    private func connect(_ address: LinkPreviewFetcher.ResolvedAddress, serverName: String) async throws {
        let connection = try XCTUnwrap(LinkPreviewConnection(
            address: address, serverName: serverName, deadline: .now() + 15, idleTimeout: 8
        ))
        defer { connection.close() }
        try await connection.open()
    }

    private static func isNAT64(_ address: LinkPreviewFetcher.ResolvedAddress) -> Bool {
        guard case let .v6(bytes) = address else { return false }
        return Array(bytes.prefix(12)) == [0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]
    }

    private static func isRealIPv6(_ address: LinkPreviewFetcher.ResolvedAddress) -> Bool {
        guard case .v6 = address else { return false }
        return !isNAT64(address)
    }

    /// The kind of network in use, for the log: the result only counts for this one.
    private static func interface() async -> String {
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        for await path in monitor where path.status == .satisfied {
            let used = path.usesInterfaceType(.cellular) ? "cellular"
                : path.usesInterfaceType(.wifi) ? "Wi-Fi"
                : path.usesInterfaceType(.wiredEthernet) ? "wired" : "other"
            let available = path.availableInterfaces.map { "\($0.name) \($0.type)" }.joined(separator: ", ")
            return "\(used) (available: \(available))"
        }
        return "unknown"
    }
}
