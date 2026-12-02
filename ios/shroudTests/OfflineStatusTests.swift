import Testing
@testable import shroud

/// The Offline banner must stay put until the app is really back online: it used to slide out
/// and in with every 3 s poll while there was a network but no server.
struct OfflineStatusTests {
    @Test func startsOnline() {
        #expect(!OfflineStatus().isOffline)
    }

    @Test func staysOfflineThroughPollsWhileTheServerIsDown() {
        var status = OfflineStatus()
        status.chatListRefreshed(reachedServer: false)
        for _ in 0 ..< 10 {
            // Each poll first notes that the network is up, then its request fails.
            status.networkChanged(hasNetwork: true)
            #expect(status.isOffline)
            status.chatListRefreshed(reachedServer: false)
            #expect(status.isOffline)
        }
    }

    @Test func comesBackWhenTheServerAnswers() {
        var status = OfflineStatus()
        status.chatListRefreshed(reachedServer: false)
        status.chatListRefreshed(reachedServer: true)
        #expect(!status.isOffline)
    }

    @Test func staysOfflineWithoutANetwork() {
        var status = OfflineStatus()
        status.networkChanged(hasNetwork: false)
        // A request that was already on its way may still succeed.
        status.chatListRefreshed(reachedServer: true)
        #expect(status.isOffline)
        status.networkChanged(hasNetwork: true)
        #expect(!status.isOffline)
    }

    @Test func staysOfflineWhenTheNetworkReturnsUntilTheServerAnswers() {
        var status = OfflineStatus()
        status.networkChanged(hasNetwork: false)
        status.chatListRefreshed(reachedServer: false)
        status.networkChanged(hasNetwork: true)
        #expect(status.isOffline)
        status.chatListRefreshed(reachedServer: true)
        #expect(!status.isOffline)
    }
}
