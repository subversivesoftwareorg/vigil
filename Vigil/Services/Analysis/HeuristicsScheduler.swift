import Foundation

/// Runs `HeuristicsEngine` analysis off the main actor.
///
/// A process snapshot arrives every couple of seconds, and analyzing a full
/// process list takes on the order of 100 ms, long enough to stall the UI if
/// it ran on the main actor. Here it runs on the concurrent pool instead.
///
/// One analysis runs at a time and results are published in the order the
/// snapshots were submitted. A snapshot that is still waiting when a newer one
/// arrives is replaced by it: each snapshot is a complete picture, so the newer
/// one supersedes the older. The newest snapshot is always analyzed, so a
/// burst of submissions followed by silence still ends with the last one
/// analyzed.
@Observable @MainActor
final class HeuristicsScheduler {

    /// Analysis of the newest snapshot analyzed so far.
    private(set) var latestResult: HeuristicsResult?

    private let analyze: @Sendable (HeuristicsEngine) -> HeuristicsResult
    @ObservationIgnored private var pending: HeuristicsEngine?
    @ObservationIgnored private var drainTask: Task<Void, Never>?

    /// - Parameter analyze: the work to run per snapshot. Tests substitute
    ///   their own to observe or pace it.
    init(analyze: @escaping @Sendable (HeuristicsEngine) -> HeuristicsResult = { $0.analyze() }) {
        self.analyze = analyze
    }

    /// Queues a snapshot for analysis, replacing any snapshot still waiting.
    func submit(_ engine: HeuristicsEngine) {
        pending = engine
        // A running drain loop picks the new snapshot up when it next looks.
        guard drainTask == nil else { return }
        drainTask = Task { await self.drain() }
    }

    /// Returns once every submitted snapshot has been analyzed or replaced.
    func waitUntilIdle() async {
        while let task = drainTask {
            await task.value
        }
    }

    // MARK: - Drain Loop

    /// Runs on the main actor except while awaiting `run`, so `pending`,
    /// `drainTask` and `latestResult` are only touched there. The loop's last
    /// check of `pending` and the reset of `drainTask` happen with no
    /// suspension between them, so a submit always either lands before that
    /// check or finds `drainTask` nil and starts a new loop.
    private func drain() async {
        while let engine = pending {
            pending = nil
            latestResult = await Self.run(analyze, on: engine)
        }
        drainTask = nil
    }

    @concurrent
    private nonisolated static func run(
        _ analyze: @Sendable (HeuristicsEngine) -> HeuristicsResult,
        on engine: HeuristicsEngine
    ) async -> HeuristicsResult {
        analyze(engine)
    }
}
