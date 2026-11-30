import Foundation

/// Outcome of one `Runtime.runCycle` run.
public struct CycleReport: Sendable {
    public var ingest = IngestReport()
    public var cards = 0
    public var vectorsStored = 0
    public var writingStyleCreated = false
    public var cancelled = false
    public var seconds = 0.0
    public var warnings: [String] = []
}

/// Accumulates `CycleProgress` under a lock, since progress arrives from several tasks.
private final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var state = CycleProgress()
    private let sink: (@Sendable (CycleProgress) -> Void)?
    init(sink: (@Sendable (CycleProgress) -> Void)?) { self.sink = sink }
    func update(_ change: (inout CycleProgress) -> Void) {
        lock.lock(); change(&state); let copy = state; lock.unlock()
        sink?(copy)
    }
}

/// Builds the live objects from configuration. One per process (CLI command, app launch, scheduled run); owns the
/// database connection.
public final class Runtime: @unchecked Sendable {
    public let paths: AppPaths
    public let config: OffloadConfig
    public let store: KnowledgeStore
    public let embedder: Embedder
    /// Embeds what earlier notification and screen cases said (`IntentRetriever`): `config.episodeEmbedding`, or `embedder`.
    public let episodeEmbedder: Embedder
    /// The model on this Mac that reads notifications and the screen (`IntentRecognizer`), or nil when none is set, it
    /// cannot be built, or it does not run on this Mac (`ModelProfile.runsOnThisMac`). Nothing stands in for it: without
    /// it, double taps and notification offers are off.
    public let intentModel: LanguageModel?
    /// The configured model (redacting when hosted), used by the assistant's own runs.
    public let baseAssistantModel: LanguageModel
    /// The model for all other requests: `baseAssistantModel` with the assistant's tools, read-only (`ToolingModel`).
    public var assistantModel: LanguageModel {
        ToolingModel(inner: baseAssistantModel) { [weak self] in await self?.makeRequestAgent() }
    }
    /// Supplies the computer controller request tools may use to inspect the screen, or nil if not permitted.
    /// Set by the app once permissions are known; nil in the CLI.
    public var requestComputer: (@Sendable () -> ComputerController?)? {
        get { requestComputerLock.lock(); defer { requestComputerLock.unlock() }; return _requestComputer }
        set { requestComputerLock.lock(); _requestComputer = newValue; requestComputerLock.unlock() }
    }
    private let requestComputerLock = NSLock()
    private var _requestComputer: (@Sendable () -> ComputerController?)?
    public let memory: MemoryService
    public let searcher: HybridSearcher
    public let indexer: Indexer
    public let history: CycleHistory
    /// Reasons a configured model or embedder was replaced by the built-in one, or, for the intent model, is not used.
    public let fallbackNotes: [String]
    /// Whether a model or embedder set is on Ollama and `startOllama` is on: the app then starts Ollama when it opens.
    public let startsOllama: Bool
    /// Serializes ingestion so a cycle and live sync never read and index the same changed file concurrently.
    private let ingestGate = AsyncMutex()
    /// The user's MCP servers, connected on first use and kept until `shutdownAssistantTools`.
    let assistantTools = AssistantToolState()

    /// `assistant` overrides the configured model (for tests and library embedders).
    public init(paths: AppPaths = AppPaths(), config: OffloadConfig? = nil, assistant: LanguageModel? = nil) throws {
        self.paths = paths
        let cfg = try config ?? paths.loadConfig()
        self.config = cfg
        try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        self.store = try KnowledgeStore(path: paths.database.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.database.path)
        // The index holds raw text: exclude it from Time Machine and Spotlight.
        var dir = paths.support
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        FileManager.default.createFile(atPath: paths.support.appendingPathComponent(".metadata_never_index").path, contents: Data())

        // A model that cannot be built (CLI uninstalled, key missing) falls back to the built-in one with a note.
        var notes: [String] = []
        // The Claude CLI reaches lookup and task tools through the bundled `offload` MCP server.
        var helper: ClaudeCLIModel.MemoryServer?
        let wantsLookups = cfg.assistant.provider == .claudeCLI && cfg.assistant.memoryTools == true
        let wantsTasks = cfg.assistant.provider == .claudeCLI && cfg.assistant.agentTools == true
        if wantsLookups || wantsTasks {
            helper = ClaudeCLIModel.MemoryServer.locate(home: paths.support)
            if helper == nil { notes.append("Claude cannot use Offload's tools: the `offload` command was not found next to the app. It answers from the excerpts it is given.") }
        }
        func resolve(_ role: String, _ profile: ModelProfile, _ override: LanguageModel?, lookups: ClaudeCLIModel.MemoryServer? = nil, tasks: ClaudeCLIModel.MemoryServer? = nil) -> LanguageModel {
            if let override { return override.redactingIfHosted() }
            do { return try Self.makeModel(profile, memoryServer: lookups, taskServer: tasks) }
            catch { notes.append("\(role) model unavailable (\(error)); using the built-in model"); return AppleOnDeviceModel() }
        }
        self.baseAssistantModel = resolve("Assistant", cfg.assistant, assistant, lookups: wantsLookups ? helper : nil, tasks: wantsTasks ? helper : nil)
        if let e = try? Self.makeEmbedder(cfg.embedding) { self.embedder = e } else {
            notes.append("Embedding model unavailable; using the built-in one")
            self.embedder = AppleContextualEmbedder()
        }
        // An intent model that is not on this Mac or cannot be built is not used, and nothing stands in for it; an
        // episode embedder that cannot be built falls back to the index's. On Ollama, either starts it when a request
        // finds it down (that request fails; `IntentRetriever.predict` then ranks by words).
        let launcher = cfg.startOllama ? OllamaLauncher.shared : nil
        if let p = cfg.intent {
            if !p.runsOnThisMac {
                notes.append("The model set to read notifications and the screen (\(p.model ?? p.provider.rawValue)) does not run on this Mac, so it is not used: double taps and notification offers are off until one that does is set")
                self.intentModel = nil
            } else {
                do {
                    let model = try Self.makeModel(p)
                    self.intentModel = launcher.map { OllamaClient.serves(p.baseURL) ? OllamaStartingModel(inner: model, launcher: $0) : model } ?? model
                } catch {
                    notes.append("Intent model unavailable (\(error)); double taps and notification offers are off until it works")
                    self.intentModel = nil
                }
            }
        } else { self.intentModel = nil }
        if let p = cfg.episodeEmbedding {
            if let e = try? Self.makeEmbedder(p) {
                self.episodeEmbedder = launcher.map { OllamaClient.serves(p.baseURL) ? OllamaStartingEmbedder(inner: e, launcher: $0) : e } ?? e
            } else {
                notes.append("Embedding model for earlier cases unavailable; using the index's")
                self.episodeEmbedder = self.embedder
            }
        } else { self.episodeEmbedder = self.embedder }
        self.fallbackNotes = notes
        self.startsOllama = cfg.startOllama
            && ([cfg.intent?.baseURL, cfg.episodeEmbedding?.baseURL, cfg.embedding.baseURL].contains { OllamaClient.serves($0) }
                || (cfg.assistant.provider == .openaiCompatible && OllamaClient.serves(cfg.assistant.baseURL)))
        self.indexer = Indexer(store: store, embedder: embedder)
        self.history = CycleHistory(url: paths.support.appendingPathComponent("history.jsonl"))
        self.searcher = HybridSearcher(store: store, embedder: embedder)
        self.memory = MemoryService(store: store, searcher: searcher)
    }

    // MARK: - Factories

    /// Builds the model for `p`. Hosted models are wrapped in `RedactingModel` so nothing reaches a provider without
    /// passing `PIIScan`; local models are returned unwrapped.
    public static func makeModel(_ p: ModelProfile, memoryServer: ClaudeCLIModel.MemoryServer? = nil, taskServer: ClaudeCLIModel.MemoryServer? = nil) throws -> LanguageModel {
        try buildModel(p, memoryServer: memoryServer, taskServer: taskServer).redactingIfHosted()
    }

    private static func buildModel(_ p: ModelProfile, memoryServer: ClaudeCLIModel.MemoryServer? = nil, taskServer: ClaudeCLIModel.MemoryServer? = nil) throws -> LanguageModel {
        switch p.provider {
        case .apple: return AppleOnDeviceModel()
        case .openaiCompatible:
            guard let base = p.baseURL.flatMap(URL.init(string:)), let model = p.model else { throw LLMError.unavailable("model profile needs baseURL and model") }
            return OpenAICompatibleModel(baseURL: base, model: model, apiKey: p.keyAccount.flatMap { Keychain.get(account: $0) }, vision: p.vision ?? false,
                                         nativeTools: p.nativeTools ?? false, thinking: p.thinking)
        case .claudeCLI: return try ClaudeCLIModel(model: p.model, memoryServer: memoryServer, taskServer: taskServer, taskVision: p.vision == true)
        case .codexCLI: return try CodexCLIModel(model: p.model)
        case .anthropic:
            guard let model = p.model, let account = p.keyAccount, let key = Keychain.get(account: account) else {
                throw LLMError.unavailable("Anthropic profile needs a model and an API key stored in the Keychain")
            }
            return AnthropicModel(model: model, apiKey: key, nativeTools: p.nativeTools ?? true)
        }
    }

    public static func makeEmbedder(_ p: EmbeddingProfile) throws -> Embedder {
        switch p.kind {
        case .appleContextual: return AppleContextualEmbedder()
        case .appleSentence: return AppleSentenceEmbedder()
        case .hashing: return HashingEmbedder()
        case .openaiCompatible:
            guard let base = p.baseURL.flatMap(URL.init(string:)), let model = p.model else { throw LLMError.unavailable("embedding profile needs baseURL and model") }
            let embedder = OpenAICompatibleEmbedder(baseURL: base, model: model, apiKey: p.keyAccount.flatMap { Keychain.get(account: $0) })
            // A remote endpoint sees every chunk and query, so it gets redacted text.
            return base.isLoopbackHost ? embedder : RedactingEmbedder(embedder)
        }
    }

    // MARK: - Sources

    /// Returns one connector per configured folder.
    public func folderConnectors() -> [FilesConnector] {
        config.folders.map { FilesConnector(root: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) }
    }

    /// Returns a connector for every enabled source.
    public func connectors() -> [Connector] {
        var out: [Connector] = folderConnectors()
        if !config.imessageChats.isEmpty { out.append(IMessageConnector(selectedChatIDs: Set(config.imessageChats))) }
        if !config.whatsappChats.isEmpty { out.append(WhatsAppConnector(selectedChatIDs: Set(config.whatsappChats))) }
        if config.mailEnabled { out.append(MailConnector()) }
        if config.calendarEnabled { out.append(CalendarConnector()) }
        if config.appleNotesEnabled { out.append(AppleNotesConnector()) }
        if let siyuan = config.siyuanPath { out.append(SiYuanConnector(dataDirectory: URL(fileURLWithPath: (siyuan as NSString).expandingTildeInPath))) }
        if config.gmailEnabled || config.googleCalendarEnabled {
            let auth = GoogleAuth()
            if config.gmailEnabled { out.append(GmailConnector(auth: auth, cacheURL: paths.support.appendingPathComponent("gmail-metadata.json"))) }
            if config.googleCalendarEnabled { out.append(CalendarConnector(source: GoogleCalendarSource(auth: auth), bucket: "calendar:google")) }
        }
        return out
    }

    // MARK: - Live sync

    /// Re-indexes what changed on disk under `paths` (a folder means everything beneath it): new and edited files are
    /// read and indexed; deleted ones are removed with their chunks and vectors.
    @discardableResult
    public func syncChanged(paths: [String]) async -> IngestReport {
        var total = IngestReport()
        // Only folders already read once: a folder's first read is a deliberate step (onboarding or a cycle).
        let connectors = folderConnectors().filter { connector in
            paths.contains { connector.scopedPath(for: $0) != nil } && ((try? store.hasBeenRead(bucket: connector.bucket)) ?? false)
        }
        if connectors.isEmpty { return total }
        let pipeline = IngestPipeline(store: store, indexer: indexer)
        await ingestGate.withLock {
            for connector in connectors where !Task.isCancelled {
                do { total.absorb(try await pipeline.sync(paths: paths, connector: connector)) }
                catch { total.sourceErrors[connector.bucket] = "\(error)" }
            }
            // Retry failed embeddings now rather than waiting for the nightly cycle.
            _ = try? await indexer.embedPending()
        }
        return total
    }

    // MARK: - Nightly cycle

    /// Reads new items, embeds pending chunks, and prepares suggestions. A failing stage is reported and does not stop
    /// later stages. Cancellation stops at the next item; what was already read stays read and the next run resumes.
    public func runCycle(
        skipProactive: Bool = false, maxItemsPerSource: Int? = nil, progress: (@Sendable (CycleProgress) -> Void)? = nil
    ) async -> CycleReport {
        let started = Date()
        var report = CycleReport()
        let tracker = ProgressTracker(sink: progress)
        @Sendable func emit(_ stage: CycleProgress.Stage, _ message: String) { tracker.update { $0.stage = stage; $0.message = message } }

        let connectors = self.connectors()
        if connectors.isEmpty { report.warnings.append("No sources are configured. Choose what to read in Settings, or run: offload sources add-folder <path>") }

        emit(.reading, "Reading your sources")
        do {
            let pipeline = IngestPipeline(store: store, indexer: indexer)
            report.ingest = try await ingestGate.withLock {
                try await pipeline.run(connectors: connectors, maxItemsPerSource: maxItemsPerSource) { p in
                    tracker.update { state in
                        switch p.lastVerdict {
                        case .survivor: state.kept += 1
                        case .junk, .failed: state.skipped += 1
                        }
                        state.stage = .reading; state.source = SourceNames.friendly(p.bucket)
                        state.done = p.done; state.total = p.total; state.currentTitle = p.lastTitle
                        state.message = "Reading \(state.source ?? "")"
                    }
                }
            }
            for (bucket, error) in report.ingest.sourceErrors { report.warnings.append("\(SourceNames.friendly(bucket)): \(error)") }
            if let w = try? WritingStyle.createIfNeeded(at: paths.writingStyle, store: store) { report.writingStyleCreated = w }
        } catch { report.warnings.append("reading failed: \(error)") }

        if Task.isCancelled { return finish(&report, started: started, cancelled: true) }
        tracker.update { $0.source = nil; $0.currentTitle = nil; $0.done = 0; $0.total = 0 }
        emit(.embedding, "Indexing")
        do { report.vectorsStored = try await indexer.embedPending() } catch { report.warnings.append("indexing failed: \(error)") }
        // Re-learns how earlier cases are weighed when predicting a request, from the user's answers, on this Mac; the
        // learned weights are used only if they beat the hand-set ones on the newest requests. Vectors left by other
        // embedders (an earlier setting, `offload episodes compare`) go.
        if !Task.isCancelled {
            _ = try? store.pruneEpisodeVectors(keeping: episodeEmbedder.name)
            do { try await IntentRanker.train(store: store, embedder: episodeEmbedder) } catch { report.warnings.append("learning from your answers failed: \(error)") }
        }

        tracker.update { $0.done = 0; $0.total = 0 }
        if !skipProactive, !Task.isCancelled {
            emit(.suggestions, "Preparing suggestions")
            do {
                report.cards = try await ProactivePlanner(store: store, memory: memory, model: assistantModel, profile: config.profile).run().count
            } catch is CancellationError { return finish(&report, started: started, cancelled: true)
            } catch { report.warnings.append("suggestions failed: \(error)") }
        }
        return finish(&report, started: started, cancelled: Task.isCancelled)
    }

    private func finish(_ report: inout CycleReport, started: Date, cancelled: Bool) -> CycleReport {
        report.cancelled = cancelled
        report.seconds = Date().timeIntervalSince(started)
        let i = report.ingest
        history.append(CycleRecord(
            id: UUID().uuidString, date: started, seconds: report.seconds, kept: i.survivors, skipped: i.junk, failed: i.failed,
            suggestions: report.cards, warnings: report.warnings, cancelled: cancelled))
        return report
    }
}
