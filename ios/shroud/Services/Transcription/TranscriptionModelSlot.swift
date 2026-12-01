import Foundation

#if DEBUG

/// Which transcription path holds the model slot: real notes (Whisper) or the debug test engine.
nonisolated enum SlotOwner: Sendable { case normal, test }

/// Arbiter that keeps the normal (Whisper) and the test (Qwen3-ASR) model from being loaded at the
/// same time on a phone. One `run` body executes at a time and a body is never interrupted. When
/// the owner of a `run` differs from the owner of the previous one, the previous owner's evictor
/// (see `register`) runs first, inside the slot and before the new body, so a model is freed only
/// once nothing decodes with it. It exists only in debug builds; a release build has no slot and
/// each path behaves as it always did.
///
/// Holds no audio, text or model: it only orders calls.
///
/// Cancellation of a waiter: a caller cancelled while queued keeps its place and is not woken
/// early. When its turn comes it takes no eviction and runs no body: it hands the slot straight to
/// the next waiter and throws `CancellationError`. That keeps one invariant, "every wake-up owns
/// the slot and passes it on exactly once", so a cancelled waiter can neither leave the slot held
/// nor be resumed twice. The cost is that it throws when its turn comes, not the moment it is
/// cancelled, which is at most one running body later.
actor TranscriptionModelSlot {
    /// The app-wide slot both real sessions use. Tests build their own `TranscriptionModelSlot()`.
    static let shared = TranscriptionModelSlot()

    private var evictors: [SlotOwner: @Sendable () async throws -> Void] = [:]
    /// The owner whose model may still be loaded. Updated only after a successful eviction.
    private var lastOwner: SlotOwner?
    /// True while a body (or an eviction) holds the slot.
    private var held = false
    /// Callers waiting for the slot, first in first out. Each continuation is resumed exactly once,
    /// by `release`, which pops it.
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// How many callers are queued behind the running body. For tests that need to know a caller
    /// is parked before they go on.
    var waitingCount: Int { waiters.count }

    /// Sets what frees `owner`'s model when the other owner needs the slot. Replaces an earlier one.
    func register(_ owner: SlotOwner, evict: @escaping @Sendable () async throws -> Void) {
        evictors[owner] = evict
    }

    /// Like `register`, but keeps an evictor that is already set. Lets the app-wide session
    /// register itself lazily without a race or overwriting a test's evictor.
    func registerIfAbsent(_ owner: SlotOwner, evict: @escaping @Sendable () async throws -> Void) {
        if evictors[owner] == nil { evictors[owner] = evict }
    }

    /// Runs `body` as `owner` once no other body is running. Evicts the previous owner first when it
    /// differs. If that eviction throws, the slot is freed, the error reaches the caller, and the
    /// previous owner stays recorded so the next switch tries the eviction again. The slot is
    /// released on every path: return, throw, or cancellation inside the body. `body` must not call
    /// `run` itself; the slot is not re-entrant.
    func run<T: Sendable>(
        _ owner: SlotOwner,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        // Human: take the slot (queueing if held), then run eviction and body, always releasing.
        // Agent: CALLS acquire() then release() in defer; a cancelled waiter throws before any work.
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        if let previous = lastOwner, previous != owner {
            try await evictors[previous]?()
        }
        lastOwner = owner
        return try await body()
    }

    /// Returns once the caller holds the slot. Not cancellable on purpose; see the type comment.
    private func acquire() async {
        if !held {
            held = true
            return
        }
        // The slot stays `held` across the hand-off in `release`, so no newcomer can slip in.
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            held = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

#endif
