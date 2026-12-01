import SwiftUI

/// Application entry — hosts onboarding navigation from the design file.
@main
struct ShroudApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // Frees the voice-note model on a memory warning and in the background; registered once.
        TranscriptionMemoryRelief.shared.start()
        #if DEBUG
        // Temporary: the Qwen3-ASR device load test, kept until the owner has run it on his iPhone.
        QwenLoadTest.startIfRequested()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}
