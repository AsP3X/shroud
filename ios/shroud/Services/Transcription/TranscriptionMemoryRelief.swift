import UIKit

/// Frees the voice-note model when the app no longer needs it in memory: on a memory warning, when
/// the app goes to the background, and when the chats lock.
///
/// Human: Qwen3-ASR 0.6B takes about 1.5–1.9 GB once loaded, on phones with 6–8 GB. Left resident,
/// it makes a backgrounded Shroud the first app iOS kills, and under a memory warning it is what
/// gets the app killed in the foreground. A memory warning calls `onMemoryWarning`
/// (`TranscriptionSession.releaseMemory`: frees the model after any transcription in flight, which
/// completes). Background and lock call `onLockOrBackground`
/// (`TranscriptionSession.cancelTranscriptionsAndFreeModel`: cancels transcriptions running or
/// queued, then frees the model; a model download carries on). The next note loads the model again
/// (a second or two). The observers are registered once, from `ShroudApp.init` (`start`); the lock
/// arrives from `RootView` (`appLocked`), as the app posts no notification for it.
/// Agent: OBSERVES didReceiveMemoryWarningNotification and didEnterBackgroundNotification on the
/// injected center; CALLS the matching closure in a new task per trigger; holds no audio or text.
@MainActor
final class TranscriptionMemoryRelief {
    /// The app's instance, over the shared session.
    static let shared = TranscriptionMemoryRelief(
        center: .default,
        onMemoryWarning: { await TranscriptionSession.shared.releaseMemory() },
        onLockOrBackground: { await TranscriptionSession.shared.cancelTranscriptionsAndFreeModel() }
    )

    private let center: NotificationCenter
    private let onMemoryWarning: @Sendable () async -> Void
    private let onLockOrBackground: @Sendable () async -> Void
    private var observers: [any NSObjectProtocol] = []

    /// - Parameters:
    ///   - center: Where the two notifications arrive; tests pass a center of their own.
    ///   - onMemoryWarning: Frees the model after any work in flight.
    ///   - onLockOrBackground: Cancels transcription work, then frees the model.
    init(
        center: NotificationCenter,
        onMemoryWarning: @escaping @Sendable () async -> Void,
        onLockOrBackground: @escaping @Sendable () async -> Void
    ) {
        self.center = center
        self.onMemoryWarning = onMemoryWarning
        self.onLockOrBackground = onLockOrBackground
    }

    /// How many observers are registered (two once started). For tests.
    var observerCount: Int { observers.count }

    /// Registers the two observers (memory warning → `onMemoryWarning`, background →
    /// `onLockOrBackground`). Calling it again does nothing.
    func start() {
        guard observers.isEmpty else { return }
        let routes = [
            (UIApplication.didReceiveMemoryWarningNotification, onMemoryWarning),
            (UIApplication.didEnterBackgroundNotification, onLockOrBackground),
        ]
        for (name, action) in routes {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { await action() }
            }
            observers.append(observer)
        }
    }

    /// The chats locked: transcription work is cancelled and the model freed, like in the background.
    func appLocked() {
        let action = onLockOrBackground
        Task { await action() }
    }
}
