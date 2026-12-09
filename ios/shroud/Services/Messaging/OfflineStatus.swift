import Foundation

/// Whether the app shows itself as offline, kept as two separate facts.
///
/// Human: One flag used to hold both. With Wi-Fi up but the server down, the 3 s poll cleared it
/// ("there is a network") and the next failed request set it again, so the Offline banner slid
/// out and back in every 3 seconds. Now neither fact can overwrite the other.
/// Agent: `hasNetwork` comes only from `ConnectivityMonitor`; `serverUnreachable` only from the
/// chat list refresh, the one request the poll always repeats. A second source for the latter
/// (contacts, a thread) could disagree with it and make the banner move again.
nonisolated struct OfflineStatus: Equatable, Sendable {
    private var hasNetwork = true
    private var serverUnreachable = false

    var isOffline: Bool { !hasNetwork || serverUnreachable }

    /// The device has a usable network path, or lost it. Says nothing about the server.
    mutating func networkChanged(hasNetwork: Bool) {
        self.hasNetwork = hasNetwork
    }

    /// A chat list refresh ended.
    mutating func chatListRefreshed(reachedServer: Bool) {
        serverUnreachable = !reachedServer
    }
}
