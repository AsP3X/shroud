import UIKit

/// Keeps the screen from auto-locking while a speech-model download runs, and puts the setting
/// back afterwards.
///
/// Human: Model downloads are plain URLSession data tasks; when the phone auto-locks the app is
/// suspended and a download of about 1 GB fails part-way. Holding `isIdleTimerDisabled` while one
/// runs keeps it going as long as the app stays open. Two downloads can overlap (the voice-note
/// model and a Developer-screen test model), so holds are counted: the first `begin` remembers the
/// value it found and sets true, the last `end` restores that value. Used by the app's engine
/// (`SherpaQwenEngine`, through `whileRunning`) and by the Developer screen's `QwenDownloads`.
/// Agent: READS/WRITES the injected idle-timer pair (UIApplication.isIdleTimerDisabled in the app)
/// on the main actor only; holds no audio, text or file.
@MainActor
final class ScreenAwake {
    /// The app's one counter, over `UIApplication.shared.isIdleTimerDisabled`.
    nonisolated static let shared = ScreenAwake(
        isDisabled: { UIApplication.shared.isIdleTimerDisabled },
        setDisabled: { UIApplication.shared.isIdleTimerDisabled = $0 }
    )

    private let isDisabled: @MainActor @Sendable () -> Bool
    private let setDisabled: @MainActor @Sendable (Bool) -> Void
    /// Holds not yet ended.
    private var holds = 0
    /// What the idle timer was before the first of the current holds.
    private var before = false

    /// `nonisolated` so `shared` can be built from any context; it only stores the two closures.
    nonisolated init(
        isDisabled: @escaping @MainActor @Sendable () -> Bool,
        setDisabled: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        self.isDisabled = isDisabled
        self.setDisabled = setDisabled
    }

    /// Whether a hold is in place. For tests.
    var isHolding: Bool { holds > 0 }

    /// Starts a hold: the screen stays awake until every hold has ended.
    func begin() {
        if holds == 0 {
            before = isDisabled()
            setDisabled(true)
        }
        holds += 1
    }

    /// Ends one hold; the last one puts back the value the first found. An `end` without a
    /// `begin` does nothing.
    func end() {
        guard holds > 0 else { return }
        holds -= 1
        if holds == 0 { setDisabled(before) }
    }

    /// Runs `work` inside a hold that ends however `work` ends: returning, throwing or cancelled.
    nonisolated func whileRunning<T>(_ work: () async throws -> T) async throws -> T {
        await begin()
        do {
            let value = try await work()
            await end()
            return value
        } catch {
            await end()
            throw error
        }
    }
}
