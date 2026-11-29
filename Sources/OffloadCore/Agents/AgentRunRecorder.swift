import Foundation

/// Writes one run of the assistant to the run log (see `AgentRunRecord`) as its events arrive: each action becomes a
/// step, worded as the notch words it, and the run's end says how it ended. Steps are written as they happen, so a
/// run the app did not live to finish still shows how far it got.
///
/// Feed it every event of the run (`handle`). Writing to the log must never stop a run, so a write that fails is
/// dropped.
public final class AgentRunRecorder: @unchecked Sendable {
    private let store: KnowledgeStore
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// nil when the run could not be started in the log: then nothing is written.
    public let runID: String?
    private var index = 0
    private var finished = false

    public init(store: KnowledgeStore, surface: String, episodeID: String?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store; self.now = now
        runID = try? store.beginAgentRun(surface: surface, episodeID: episodeID, at: now())
    }

    public func handle(_ event: AgentEvent) {
        lock.lock(); defer { lock.unlock() }
        guard let runID, !finished else { return }
        switch event {
        case .action(let a):
            index += 1
            try? store.beginAgentStep(run: runID, index: index, tool: a.tool, title: AgentActivity.title(a), at: now())
        case .actionEnded(let failed):
            guard index > 0 else { return }
            try? store.endAgentStep(run: runID, index: index, failed: failed, at: now())
        case .finished(let result):
            finished = true
            let (status, detail) = Self.status(result.status)
            try? store.finishAgentRun(runID, status: status, detail: detail, at: now())
        default:
            break
        }
    }

    static func status(_ s: AgentResult.Status) -> (AgentRunRecord.Status, String?) {
        switch s {
        case .done: return (.done, nil)
        case .couldNot: return (.couldNot, nil)
        case .maxSteps: return (.maxSteps, nil)
        case .cancelled: return (.cancelled, nil)
        case .failed(let why): return (.failed, why)
        }
    }
}
