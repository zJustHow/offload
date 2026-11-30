import Foundation
import OffloadCore

/// Models on this Mac through Ollama, for Settings: whether a server is running, which models it has, downloads in
/// progress, and how a downloaded embedder compares with the one in use. Settings change through `AppModel`.
@MainActor
final class LocalModelsModel: ObservableObject {
    enum Server: Equatable { case checking, starting, notRunning, running(version: String) }
    struct Download: Equatable {
        var status: String
        var fraction: Double?
        var error: String?
    }
    struct Comparison: Equatable {
        var candidate: String
        var lines: [String]
    }

    @Published private(set) var server: Server = .checking
    @Published private(set) var installed: [OllamaClient.Model] = []
    @Published private(set) var downloads: [String: Download] = [:]
    @Published private(set) var comparison: Comparison?
    /// The embedder being compared, while it is.
    @Published private(set) var comparing: String?

    /// Called when a download finishes, with the model's name.
    var onDownloaded: ((String) -> Void)?
    private let client: OllamaClient
    private var tasks: [String: Task<Void, Never>] = [:]

    init(client: OllamaClient = OllamaClient()) { self.client = client }

    var chatModels: [String] { installed.filter { !$0.isEmbedding }.map(\.name) }
    var embeddingModels: [String] { installed.filter(\.isEmbedding).map(\.name) }
    func isInstalled(_ name: String) -> Bool { OllamaClient.includes(installed, name) }

    /// Asks Ollama whether it runs and what it has. While it is being started, a check that finds it down changes nothing.
    func refresh() async {
        guard let version = await client.version() else {
            if server != .starting { server = .notRunning; installed = [] }
            return
        }
        server = .running(version: version)
        installed = (try? await client.models()) ?? installed
    }

    /// Downloads `name` through Ollama, showing progress until it finishes, fails or is cancelled.
    func download(_ name: String) {
        guard tasks[name] == nil else { return }
        downloads[name] = Download(status: "Starting…")
        let client = self.client
        let throttle = ProgressThrottle()
        let report: @Sendable (OllamaClient.PullProgress) -> Void = { [weak self] step in
            guard throttle.shouldReport(step) else { return }
            Task { @MainActor in
                // A late line must not bring back a download that ended.
                guard let self, self.tasks[name] != nil else { return }
                self.downloads[name] = Download(status: Self.describe(step), fraction: step.fraction)
            }
        }
        tasks[name] = Task { [weak self] in
            do {
                try await client.pull(name, progress: report)
                guard let self else { return }
                self.tasks[name] = nil
                self.downloads[name] = nil
                await self.refresh()
                self.onDownloaded?(name)
            } catch {
                guard let self else { return }
                self.tasks[name] = nil
                self.downloads[name] = Task.isCancelled || error is CancellationError ? nil : Download(status: "", error: ErrorText.friendly(error))
            }
        }
    }

    /// Starts Ollama (`OllamaLauncher`), showing that it is starting, then whether it runs.
    func start() async {
        guard server != .starting else { return }
        if await client.version() != nil { await refresh(); return }
        server = .starting
        let ok = await OllamaLauncher.shared.ensureRunning()
        server = ok ? .checking : .notRunning
        await refresh()
    }

    func cancelDownload(_ name: String) {
        tasks[name]?.cancel()
        tasks[name] = nil
        downloads[name] = nil
    }

    func dismissError(_ name: String) { downloads[name] = nil }

    /// Replays the user's log and the bundled bilingual one with `name` and with the embedder in use.
    func compare(_ name: String, runtime: Runtime?) {
        guard let rt = runtime, comparing == nil else { return }
        comparing = name
        comparison = nil
        Task { [weak self] in
            let candidate = OpenAICompatibleEmbedder(baseURL: URL(string: OllamaClient.openAIBase)!, model: name)
            var lines: [String] = []
            do {
                let mine = try await IntentPredictionEval.compare(store: rt.store, current: rt.episodeEmbedder, candidate: candidate)
                lines.append(mine.current.cases == 0
                    ? "Your log has no requests to replay yet: it grows as you answer offers and double taps."
                    : Self.line("Your \(mine.current.cases) requests", mine))
                let bundled = try await IntentPredictionEval.compare(store: try IntentPredictionEval.syntheticStore(),
                                                                     current: rt.episodeEmbedder, candidate: candidate)
                lines.append(Self.line("A bundled set of \(bundled.current.cases) English and Chinese requests", bundled))
            } catch {
                lines.append("Couldn't compare: \(ErrorText.friendly(error))")
            }
            guard let self else { return }
            self.comparing = nil
            self.comparison = Comparison(candidate: name, lines: lines)
        }
    }

    static func line(_ what: String, _ c: IntentPredictionEval.Comparison) -> String {
        func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))%" }
        func sure(_ r: IntentPredictionEval.Report) -> String { "\(r.confident) (\(r.confident - r.confidentRight) wrong)" }
        return "\(what): the first suggestion was right \(pct(c.candidate.rightFirst)) of the time with it, \(pct(c.current.rightFirst)) "
            + "with the one in use; sure enough to skip the model \(sure(c.candidate)) against \(sure(c.current)) times; "
            + String(format: "%.0f ms against %.0f ms each.", c.candidate.medianMillis, c.current.medianMillis)
    }

    /// Ollama's statuses in plain words, with how much of the current part has come.
    static func describe(_ step: OllamaClient.PullProgress) -> String {
        let s = step.status
        if s.hasPrefix("pulling manifest") { return "Getting ready…" }
        if s.hasPrefix("pulling") {
            guard let done = step.completed, let total = step.total, total > 0 else { return "Downloading…" }
            let f = ByteCountFormatter()
            return "Downloading \(f.string(fromByteCount: done)) of \(f.string(fromByteCount: total))"
        }
        if s.hasPrefix("verifying") { return "Checking the download…" }
        if s.hasPrefix("writing") || s.hasPrefix("removing") { return "Finishing…" }
        if s == "success" { return "Done" }
        return s.prefix(1).uppercased() + s.dropFirst()
    }
}

/// Lets through a progress line when the step changes, it moved a percent, or a quarter of a second passed, so a fast
/// download does not redraw Settings hundreds of times a second.
private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (status: String, fraction: Double, at: Date)?

    func shouldReport(_ step: OllamaClient.PullProgress) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let fraction = step.fraction ?? -1, now = Date()
        if let last, last.status == step.status, abs(fraction - last.fraction) < 0.01, now.timeIntervalSince(last.at) < 0.25 { return false }
        last = (step.status, fraction, now)
        return true
    }
}

extension AppModel {
    /// The OpenAI-compatible model reading notifications and the screen, if one is set; nil when the assistant's does.
    /// Names are spelled as `OllamaClient.models` lists them, without `:latest`, so the pickers find them.
    var localIntentModel: String? {
        config.intent.flatMap { $0.provider == .openaiCompatible ? $0.model.map(OllamaClient.canonicalName) : nil }
    }
    /// The OpenAI-compatible embedder for earlier cases, if one is set; nil when the index's is used.
    var localEpisodeEmbedder: String? {
        config.episodeEmbedding.flatMap { $0.kind == .openaiCompatible ? $0.model.map(OllamaClient.canonicalName) : nil }
    }

    /// Has Ollama's `name` read notifications and the screen, without reasoning first; nil turns double taps and
    /// notification offers off (the assistant's model never reads them).
    func setIntentModel(_ name: String?) {
        update { $0.intent = name.map { ModelProfile(provider: .openaiCompatible, baseURL: OllamaClient.openAIBase,
                                                     model: OllamaClient.canonicalName($0), thinking: false) } }
    }

    /// Has Ollama's `name` embed earlier cases; nil gives them back to the index's embedder.
    func setEpisodeEmbedder(_ name: String?) {
        update { $0.episodeEmbedding = name.map { EmbeddingProfile(kind: .openaiCompatible, baseURL: OllamaClient.openAIBase,
                                                                   model: OllamaClient.canonicalName($0)) } }
    }

    /// Starts Ollama in the background when a setting uses it and it is not running (`Runtime.startsOllama`), so the
    /// first notification or double tap finds it.
    func startOllamaIfUsed() {
        guard runtime?.startsOllama == true else { return }
        Task { [weak self] in await self?.localModels.start() }
    }

    func setStartOllama(_ on: Bool) {
        update { $0.startOllama = on }
    }

    /// After a suggested model is downloaded: the reading model is put to use if none is set; an embedder is compared
    /// with the one in use first, for the user to choose.
    func localModelDownloaded(_ name: String) {
        guard let suggested = RecommendedLocalModel.all.first(where: { OllamaClient.canonicalName(name) == $0.id }) else { return }
        switch suggested.role {
        case .intent: if config.intent == nil { setIntentModel(name) }
        case .episodeEmbedding: localModels.compare(name, runtime: runtime)
        }
    }
}
