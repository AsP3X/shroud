import SwiftUI

/// Application entry — hosts onboarding navigation from the design file.
@main
struct ShroudApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        #if DEBUG
        QwenLoadTest.startIfRequested() // Temporary: the Qwen3-ASR device load test; removed in Task 11.
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}
