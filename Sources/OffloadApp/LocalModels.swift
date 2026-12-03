import Foundation
import OffloadCore

/// Models on this Mac through Ollama, for Settings: whether a server is running, which models it has, and downloads
/// in progress. Settings change through `AppModel`.
@MainActor
final class LocalModelsModel: ObservableObject {
    enum Server: Equatable { case checking, starting, notRunning, running(version: String) }
    struct Download: Equatable {
        var status: String
        var fraction: Double?
        var error: String?
    }

    @Published private(set) var server: Server = .checking
    @Published private(set) var installed: [OllamaClient.Model] = []
    @Published private(set) var downloads: [String: Download] = [:]

    /// Called when a download finishes, with the model's name.
    var onDownloaded: ((String) -> Void)?
    private let client: OllamaClient
    private var tasks: [String: Task<Void, Never>] = [:]

    init(client: OllamaClient = OllamaClient()) { self.client = client }

    var chatModels: [String] { installed.filter { !$0.isEmbedding }.map(\.name) }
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
    /// The OpenAI-compatible model suggesting requests for notifications and the screen, if one is set.
    /// Names are spelled as `OllamaClient.models` lists them, without `:latest`, so the pickers find them.
    var localIntentModel: String? {
        config.intent.flatMap { $0.provider == .openaiCompatible ? $0.model.map(OllamaClient.canonicalName) : nil }
    }

    /// Uses Ollama's `name` for notification offers and model-generated screen suggestions, without reasoning first.
    func setIntentModel(_ name: String?) {
        update { $0.intent = name.map { ModelProfile(provider: .openaiCompatible, baseURL: OllamaClient.openAIBase,
                                                     model: OllamaClient.canonicalName($0), thinking: false) } }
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

    /// After a suggested model is downloaded, it is put to use if no model is set.
    func localModelDownloaded(_ name: String) {
        guard RecommendedLocalModel.all.contains(where: { OllamaClient.canonicalName(name) == $0.id }), config.intent == nil else { return }
        setIntentModel(name)
    }
}
