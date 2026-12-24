import Foundation
import Observation
import os
import Testing
@testable import Vigil

@Suite("HeuristicsScheduler", .timeLimit(.minutes(1)))
@MainActor
struct HeuristicsSchedulerTests {

    // MARK: - Scheduling

    @Test("a burst followed by silence still analyzes the last snapshot")
    func burstThenSilence() async {
        let log = AnalysisLog()
        let scheduler = HeuristicsScheduler(analyze: log.record)

        for count in 1...5 {
            scheduler.submit(engine(processCount: count))
        }
        await scheduler.waitUntilIdle()

        #expect(log.analyzed.last == 5)
        #expect(scheduler.latestResult?.totalProcesses == 5)
    }

    @Test("snapshots arriving during an analysis collapse to the newest, analyzed next")
    func coalescesWhileBusy() async {
        let gate = Gate()
        let log = AnalysisLog()
        let scheduler = HeuristicsScheduler { engine in
            if engine.processes.count == 1 { gate.hold() }
            return log.record(engine)
        }

        scheduler.submit(engine(processCount: 1))
        await gate.waitUntilHeld()

        // The first analysis is still running, and the main actor is free.
        scheduler.submit(engine(processCount: 2))
        scheduler.submit(engine(processCount: 3))
        scheduler.submit(engine(processCount: 4))
        #expect(log.analyzed.isEmpty)

        gate.release()
        await scheduler.waitUntilIdle()

        #expect(gate.heldUntilReleased)
        #expect(log.analyzed == [1, 4])
        #expect(scheduler.latestResult?.totalProcesses == 4)
    }

    @Test("every snapshot is analyzed when analysis keeps up with arrivals")
    func analyzesEverySnapshotWhenKeepingUp() async {
        let log = AnalysisLog()
        let scheduler = HeuristicsScheduler(analyze: log.record)

        for count in 1...5 {
            scheduler.submit(engine(processCount: count))
            await scheduler.waitUntilIdle()
            #expect(scheduler.latestResult?.totalProcesses == count)
        }

        #expect(log.analyzed == [1, 2, 3, 4, 5])
    }

    @Test("analysis runs off the main thread")
    func runsOffMainThread() async {
        let log = AnalysisLog()
        let scheduler = HeuristicsScheduler(analyze: log.record)

        scheduler.submit(engine(processCount: 3))
        scheduler.submit(engine(processCount: 4))
        await scheduler.waitUntilIdle()
        scheduler.submit(engine(processCount: 5))
        await scheduler.waitUntilIdle()

        #expect(!log.ranOnMainThread.isEmpty)
        #expect(log.ranOnMainThread.allSatisfy { !$0 })
    }

    @Test("the default analysis is the engine's own")
    func defaultAnalysisMatchesEngine() async {
        let processes = [
            makeSnapshot(pid: 1, name: "launchd", path: "/sbin/launchd"),
            makeSnapshot(pid: 2, name: "Dock", path: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"),
            makeSnapshot(pid: 999, name: "mystery", path: nil, memoryBytes: 50_000_000),
        ]
        let engine = HeuristicsEngine(processes: processes, ioRates: [:], baseline: IOBaseline())
        let scheduler = HeuristicsScheduler()

        scheduler.submit(engine)
        await scheduler.waitUntilIdle()

        let direct = engine.analyze()
        let scheduled = scheduler.latestResult
        #expect(scheduled?.healthScore == direct.healthScore)
        #expect(scheduled?.findings.map(\.id) == direct.findings.map(\.id))
        #expect(scheduled?.passedChecks.map(\.id) == direct.passedChecks.map(\.id))
    }

    @Test("publishing a result notifies observers")
    func notifiesObservers() async {
        let scheduler = HeuristicsScheduler()
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = scheduler.latestResult
        } onChange: {
            changed.withLock { $0 = true }
        }

        scheduler.submit(engine(processCount: 2))
        await scheduler.waitUntilIdle()

        #expect(changed.withLock { $0 })
    }

    // MARK: - MonitoringStore

    @Test("the store publishes analysis for the last snapshot of a burst")
    func storeAnalyzesLastSnapshotOfBurst() async throws {
        let source = ManualProcessSource()
        let store = MonitoringStore()
        store.configure(processSource: source, fileSource: ManualFileSource())
        await store.startMonitoring()
        #expect(store.latestAnalysis == nil)

        // Views read latestAnalysis through the store; they must be told when it changes.
        let viewsNotified = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.latestAnalysis
        } onChange: {
            viewsNotified.withLock { $0 = true }
        }

        for count in 1...6 {
            source.send((0..<count).map { makeSnapshot(pid: Int32(500 + $0), name: "burst\($0)") })
        }

        let deadline = ContinuousClock.now + .seconds(10)
        while store.latestAnalysis?.totalProcesses != 6, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.latestAnalysis?.totalProcesses == 6)
        #expect(store.processes.count == 6)
        #expect(viewsNotified.withLock { $0 })

        await store.stopMonitoring()
    }

    // MARK: - Helpers

    /// An engine whose snapshot has `processCount` processes, so a result's
    /// `totalProcesses` says which snapshot it came from.
    private func engine(processCount: Int) -> HeuristicsEngine {
        HeuristicsEngine(
            processes: (0..<processCount).map { makeSnapshot(pid: Int32(1000 + $0), name: "proc\($0)") },
            ioRates: [:],
            baseline: IOBaseline.Snapshot(profiles: [:])
        )
    }
}

// MARK: - Test Doubles

/// Records each analysis (by snapshot size) and the thread it ran on.
private final class AnalysisLog: Sendable {
    private let entries = OSAllocatedUnfairLock(initialState: [(size: Int, onMain: Bool)]())

    @Sendable func record(_ engine: HeuristicsEngine) -> HeuristicsResult {
        let onMain = Thread.isMainThread
        let result = engine.analyze()
        entries.withLock { $0.append((engine.processes.count, onMain)) }
        return result
    }

    var analyzed: [Int] { entries.withLock { $0.map(\.size) } }
    var ranOnMainThread: [Bool] { entries.withLock { $0.map(\.onMain) } }
}

/// Holds one analysis on its background thread until the test releases it.
private final class Gate: Sendable {
    private let held = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    private let timedOut = OSAllocatedUnfairLock(initialState: false)

    /// Called from inside the analysis.
    func hold() {
        held.signal()
        if released.wait(timeout: .now() + 10) == .timedOut {
            timedOut.withLock { $0 = true }
        }
    }

    /// Suspends, without blocking the main actor, until an analysis is held.
    func waitUntilHeld() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                _ = self.held.wait(timeout: .now() + 10)
                continuation.resume()
            }
        }
    }

    func release() {
        released.signal()
    }

    /// True if the held analysis stayed held until `release()`.
    var heldUntilReleased: Bool { !timedOut.withLock { $0 } }
}

/// A process source the test feeds by hand.
private final class ManualProcessSource: ProcessDataSource {
    let processes: AsyncStream<[ProcessSnapshot]>
    private let continuation: AsyncStream<[ProcessSnapshot]>.Continuation

    init() {
        (processes, continuation) = AsyncStream.makeStream()
    }

    var isRunning: Bool { true }
    func start() async throws {}
    func stop() async { continuation.finish() }

    func send(_ snapshot: [ProcessSnapshot]) {
        continuation.yield(snapshot)
    }
}

/// A file event source that never emits.
private final class ManualFileSource: FileEventSource {
    let events: AsyncStream<[FileEvent]>
    private let continuation: AsyncStream<[FileEvent]>.Continuation

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    var isRunning: Bool { true }
    func start() async throws {}
    func stop() async { continuation.finish() }
}
