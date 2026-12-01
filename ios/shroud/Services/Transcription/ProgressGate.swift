import Synchronization

/// Lets a download's progress through only when it moved by at least a tenth of a percent (and
/// always at 100 %). The model store reports every network chunk; the gate keeps that to about a
/// thousand updates per download for the main actor. Called from the downloader's thread, hence
/// `nonisolated`; the last value sits behind a `Mutex`, which is what makes it `Sendable`.
nonisolated final class ProgressGate: Sendable {
    private let last = Mutex<Int>(-1)

    /// `fraction` clamped to 0…1 when it should be shown, else nil.
    func pass(_ fraction: Double) -> Double? {
        let clamped = fraction.isFinite ? min(1, max(0, fraction)) : 0
        let step = Int(clamped * 1000)
        return last.withLock { previous in
            guard step != previous else { return nil }
            previous = step
            return clamped
        }
    }
}
