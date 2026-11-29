import Foundation

/// Records one assistant run in the run log (`AgentRunRecord`) from its events: each action becomes a step titled as in
/// the notch, and `.finished` sets the outcome. Steps are written immediately, so a run cut short by the app exiting
/// still shows its progress. Write failures are ignored so logging never stops a run.
public final class AgentRunRecorder: @unchecked Sendable {
    private let store: KnowledgeStore
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// nil if the run row could not be created; nothing is written then.
    public let runID: String?
    private var index = 0
    private var finished = false

    public init(store: KnowledgeStore, surface: String, episodeID: String?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store; self.now = now
        runID = try? store.beginAgentRun(surface: surface, episodeID: episodeID, at: now())
    }

    /// Records `event`; call it for every event of the run.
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
