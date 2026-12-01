import Foundation
import Testing
@testable import shroud

#if DEBUG

/// The model slot: one body at a time, the previous owner evicted only between bodies.
/// Ordering is driven by gates and the slot's own waiter count, never by sleeps.
struct TranscriptionModelSlotTests {
    @Test(.timeLimit(.minutes(1)))
    func switchingOwnerEvictsThePreviousOne() async throws {
        let log = EventLog()
        let slot = await slotWith(log)
        try await slot.run(.normal) { await log.add("normal") }
        try await slot.run(.test) { await log.add("test") }
        #expect(await log.events == ["normal", "evict normal", "test"])
    }

    @Test(.timeLimit(.minutes(1)))
    func sameOwnerTwiceDoesNotEvict() async throws {
        let log = EventLog()
        let slot = await slotWith(log)
        try await slot.run(.normal) { await log.add("a") }
        try await slot.run(.normal) { await log.add("b") }
        #expect(await log.events == ["a", "b"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aRunningBodyIsNeverInterruptedByTheOtherOwner() async throws {
        let log = EventLog()
        let slot = await slotWith(log)
        let started = Gate()
        let release = Gate()
        let normal = Task {
            try await slot.run(.normal) {
                await log.add("normal start")
                await started.open()
                await release.wait()
                await log.add("normal end")
                return 42
            }
        }
        await started.wait()
        let test = Task { try await slot.run(.test) { await log.add("test"); return "t" } }
        await waitUntilWaiting(1, on: slot)
        #expect(await log.events == ["normal start"])
        await release.open()
        #expect(try await normal.value == 42)
        #expect(try await test.value == "t")
        #expect(await log.events == ["normal start", "normal end", "evict normal", "test"])
    }

    @Test(.timeLimit(.minutes(1)))
    func bothRequestedAtOnceBothFinish() async throws {
        let log = EventLog()
        let slot = await slotWith(log)
        async let normal: Int = slot.run(.normal) { await log.add("normal"); return 1 }
        async let test: Int = slot.run(.test) { await log.add("test"); return 2 }
        let (n, t) = try await (normal, test)
        #expect(n == 1 && t == 2)
        // Either owner may win the race; the other is evicted exactly once between them.
        let events = await log.events
        #expect(events == ["normal", "evict normal", "test"] || events == ["test", "evict test", "normal"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aThrowingBodyFreesTheSlot() async throws {
        let slot = TranscriptionModelSlot()
        await #expect(throws: SlotTestError.boom) {
            try await slot.run(.normal) { throw SlotTestError.boom }
        }
        #expect(try await slot.run(.normal) { "next" } == "next")
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledBodyFreesTheSlot() async throws {
        let slot = TranscriptionModelSlot()
        let started = Gate()
        let task = Task {
            try await slot.run(.normal) {
                await started.open()
                try await Task.sleep(for: .seconds(3600))
            }
        }
        await started.wait()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await slot.run(.test) { "next" } == "next")
    }

    @Test(.timeLimit(.minutes(1)))
    func aThrowingEvictorFreesTheSlotAndIsRetriedOnTheNextSwitch() async throws {
        let log = EventLog()
        let failing = Flag(true)
        let slot = TranscriptionModelSlot()
        await slot.register(.normal) {
            await log.add("evict normal")
            if await failing.value { throw SlotTestError.evictFailed }
        }
        try await slot.run(.normal) { await log.add("normal") }
        await #expect(throws: SlotTestError.evictFailed) {
            try await slot.run(.test) { await log.add("test") }
        }
        #expect(await !log.events.contains("test"))
        await failing.set(false)
        try await slot.run(.test) { await log.add("test") }
        #expect(await log.events == ["normal", "evict normal", "evict normal", "test"])
    }

    @Test(.timeLimit(.minutes(1)))
    func anOwnerWithoutAnEvictorIsFine() async throws {
        let slot = TranscriptionModelSlot()
        try await slot.run(.normal) {}
        #expect(try await slot.run(.test) { "ok" } == "ok")
    }

    /// A cancelled waiter keeps its place in the queue and throws `CancellationError` when its turn
    /// comes, without running its body; the slot then passes on to the waiter behind it.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledWaiterNeverRunsAndHandsTheSlotOn() async throws {
        let log = EventLog()
        let slot = await slotWith(log)
        let started = Gate()
        let release = Gate()
        let holder = Task {
            try await slot.run(.normal) { await started.open(); await release.wait() }
        }
        await started.wait()
        let cancelled = Task { try await slot.run(.test) { await log.add("cancelled ran") } }
        await waitUntilWaiting(1, on: slot)
        let behind = Task { try await slot.run(.normal) { await log.add("behind") } }
        await waitUntilWaiting(2, on: slot)
        cancelled.cancel()
        await release.open()
        try await holder.value
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        try await behind.value
        #expect(await log.events == ["behind"])
        #expect(try await slot.run(.test) { "free" } == "free")
    }

    /// `registerIfAbsent` (the app-wide session's lazy registration) keeps an evictor that
    /// `register` set earlier: the manual one stays.
    @Test(.timeLimit(.minutes(1)))
    func registerIfAbsentKeepsAnEvictorRegisteredEarlier() async throws {
        let log = EventLog()
        let slot = TranscriptionModelSlot()
        await slot.register(.normal) { await log.add("manual") }
        await slot.registerIfAbsent(.normal) { await log.add("lazy") }
        try await slot.run(.normal) {}
        try await slot.run(.test) {}
        #expect(await log.events == ["manual"])
    }

    // MARK: Session

    @Test(.timeLimit(.minutes(1)))
    func sessionTranscribeDoesNotDeadlockOnItsOwnPrepare() async throws {
        let engine = LoggingEngine(log: EventLog())
        let session = TranscriptionSession(engine: engine, modelKey: "slot.test.deadlock", slot: TranscriptionModelSlot())
        let out = try await session.transcribe(samples: [0, 0], sampleRate: 16_000, request: .voiceNote())
        #expect(out.text == "text")
        #expect(await engine.prepareCalls == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aNormalSessionStillTranscribesWithAFakeEngine() async throws {
        let log = EventLog()
        let engine = LoggingEngine(log: log)
        let slot = TranscriptionModelSlot()
        let session = TranscriptionSession(engine: engine, modelKey: "slot.test.fake", slot: slot)
        await slot.register(.normal) { await session.unload() }
        let url = URL(fileURLWithPath: "/nonexistent/slot-test.wav")

        let first = try await session.transcribe(fileURL: url, request: .voiceNote())
        #expect(first.text == "text")
        // A test-owner turn evicts the normal model; the next normal note prepares again.
        try await slot.run(.test) { await log.add("test") }
        let second = try await session.transcribe(fileURL: url, request: .voiceNote())
        #expect(second.text == "text")
        #expect(await engine.prepareCalls == 2)
        #expect(await log.events == ["prepare", "transcribe", "unload", "test", "prepare", "transcribe"])
    }

    /// Guards against a session that is handed a slot but never uses it.
    @Test(.timeLimit(.minutes(1)))
    func aSessionBuiltWithASlotRunsInsideIt() async throws {
        let log = EventLog()
        let engine = LoggingEngine(log: log)
        let slot = TranscriptionModelSlot()
        await slot.register(.test) { await log.add("evict test") }
        let session = TranscriptionSession(engine: engine, modelKey: "slot.test.inside", slot: slot)
        try await slot.run(.test) { await log.add("test body") }
        _ = try await session.transcribe(samples: [0, 0], sampleRate: 16_000, request: .voiceNote())
        #expect(await log.events == ["test body", "evict test", "prepare", "transcribe"])
    }

    /// The public `prepare` takes its own turn in the slot too, not only `transcribe`.
    @Test(.timeLimit(.minutes(1)))
    func aSessionsPrepareRunsInsideTheSlot() async throws {
        let log = EventLog()
        let engine = LoggingEngine(log: log)
        let slot = TranscriptionModelSlot()
        await slot.register(.test) { await log.add("evict test") }
        let session = TranscriptionSession(engine: engine, modelKey: "slot.test.prepare-inside", slot: slot)
        try await slot.run(.test) { await log.add("test body") }
        try await session.prepare()
        #expect(await log.events == ["test body", "evict test", "prepare"])
    }
}

// MARK: - Helpers

private enum SlotTestError: Error, Equatable { case boom, evictFailed }

private func slotWith(_ log: EventLog) async -> TranscriptionModelSlot {
    let slot = TranscriptionModelSlot()
    await slot.register(.normal) { await log.add("evict normal") }
    await slot.register(.test) { await log.add("evict test") }
    return slot
}

/// Yields until `count` callers are queued behind the running body; bounded by the test time limit.
private func waitUntilWaiting(_ count: Int, on slot: TranscriptionModelSlot) async {
    while await slot.waitingCount < count { await Task.yield() }
}

private actor EventLog {
    private(set) var events: [String] = []
    func add(_ event: String) { events.append(event) }
}

private actor Flag {
    private(set) var value: Bool
    init(_ value: Bool) { self.value = value }
    func set(_ value: Bool) { self.value = value }
}

/// One-shot latch: `wait` returns once `open` was called, immediately if it already was.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor LoggingEngine: TranscriptionEngine {
    nonisolated let id = "slot-logging"
    private let log: EventLog
    private(set) var prepareCalls = 0
    init(log: EventLog) { self.log = log }

    func prepare(model: TranscriptionModelID, progress: (@Sendable (Double) -> Void)?) async throws {
        prepareCalls += 1
        await log.add("prepare")
    }

    func transcribe(fileURL: URL, request: TranscriptionRequest) async throws -> TranscriptionOutput {
        await log.add("transcribe")
        return TranscriptionOutput(text: "text", language: nil, confidence: 1)
    }

    func transcribe(samples: [Float], sampleRate: Double, request: TranscriptionRequest) async throws -> TranscriptionOutput {
        await log.add("transcribe")
        return TranscriptionOutput(text: "text", language: nil, confidence: 1)
    }

    func unload() async { await log.add("unload") }
}

#endif
