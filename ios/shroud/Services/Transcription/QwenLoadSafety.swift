import Foundation
import os
import Synchronization

/// Whether there is room in the app's memory limit to load a Qwen3-ASR model now.
///
/// Human: iOS kills an app that goes over its memory limit, with no callback and no chance to say
/// why; the 0.6B takes about 1.5–1.9 GB once loaded. `os_proc_available_memory()` says how much the
/// app may still allocate, so the engine asks it before building the recogniser and, below the
/// model's threshold, answers "could not be loaded" instead of being killed. The thresholds are
/// first guesses with headroom over the measured footprint, to be tuned on real phones.
/// Agent: PURE decision in `allowsLoad`; `systemAvailable` READS os_proc_available_memory() of
/// this process only; logs nothing.
nonisolated enum QwenMemoryCheck {
    private static let mebibyte: UInt64 = 1_024 * 1_024

    /// Memory the app's model (Qwen3-ASR 0.6B) needs available before it loads: 2_300 MB. A first
    /// guess (1.5–1.9 GB footprint plus headroom), to be tuned on devices.
    static let required06B: UInt64 = 2_300 * mebibyte

    /// Memory the Developer screen's 1.7B test model needs available before it loads: 3_400 MB. A
    /// first guess, to be tuned on devices.
    static let required17B: UInt64 = 3_400 * mebibyte

    /// The threshold for `model`; nil for a model this engine never loads (Whisper).
    static func required(for model: TranscriptionModelID) -> UInt64? {
        switch model {
        case .qwen3_0_6b: required06B
        case .qwen3_1_7b: required17B
        case .base, .small, .medium: nil
        }
    }

    /// True when `available` bytes are enough to load `model`. A reading of 0 means the system
    /// could not tell (the API answers 0 when it has no figure, the simulator among others), so
    /// the load is allowed rather than refused for no reason.
    static func allowsLoad(available: UInt64, model: TranscriptionModelID) -> Bool {
        guard available > 0, let needed = required(for: model) else { return true }
        return available >= needed
    }

    /// The system's figure: bytes this process may still allocate before it hits its limit.
    @Sendable static func systemAvailable() -> UInt64 {
        UInt64(os_proc_available_memory())
    }
}

/// Remembers a model load that ended the process, so the app does not load again on its own and
/// get killed on every voice note.
///
/// Human: The flag (`transcription.qwen.loadInFlight`) is set just before the native load starts
/// and cleared when it returns or throws. If iOS kills the app in between, the flag survives. The
/// next process finds it at its first load (decided then, not at launch, and per instance, which is
/// per process for the app's one engine) and refuses every load with "could not be loaded", until
/// the person taps Transcribe on a voice note (`allowRetry`): that clears the flag and tries once
/// more. Automatic transcription of sent notes never clears it. A refusal clears nothing.
/// Agent: READS/WRITES one Bool in `defaults` under `key`; logs nothing; THROWS
/// TranscriptionEngineError.modelLoadFailed when refusing. `@unchecked Sendable` is true because
/// the only mutable state (`refusing`) is behind a Mutex, `key` is immutable, and `UserDefaults` is
/// documented as thread-safe (its type is just not annotated Sendable in this SDK).
nonisolated final class QwenLoadGuard: @unchecked Sendable {
    /// The app engine's flag key.
    static let appKey = "transcription.qwen.loadInFlight"

    private let defaults: UserDefaults
    private let key: String
    /// nil until this instance's first load decides; then whether loads are refused.
    private let refusing = Mutex<Bool?>(nil)

    /// - Parameters:
    ///   - defaults: Where the flag lives (`.standard` in the app; tests pass a suite of their own).
    ///   - key: The flag's key.
    init(defaults: UserDefaults = .standard, key: String = QwenLoadGuard.appKey) {
        self.defaults = defaults
        self.key = key
    }

    /// The person asked for this run: forget a load that ended an earlier process and try again.
    func allowRetry() {
        refusing.withLock { $0 = false }
        defaults.removeObject(forKey: key)
    }

    /// Throws `.modelLoadFailed` when an earlier process ended inside a load and nobody retried.
    /// The first call in this instance reads the flag; later calls keep that answer.
    func refuseIfAnEarlierLoadEndedTheApp() throws {
        let refuses = refusing.withLock { state -> Bool in
            if let state { return state }
            let found = defaults.bool(forKey: key)
            state = found
            return found
        }
        if refuses { throw TranscriptionEngineError.modelLoadFailed }
    }

    /// Runs the native load `body` with the flag set, clearing it when `body` returns or throws.
    func whileLoading<T>(_ body: () throws -> T) throws -> T {
        defaults.set(true, forKey: key)
        defer { defaults.removeObject(forKey: key) }
        return try body()
    }
}
