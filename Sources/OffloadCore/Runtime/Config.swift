import Foundation
import Security

/// Which language model to use and how to reach it.
public struct ModelProfile: Codable, Equatable, Sendable {
    public enum Provider: String, Codable, Sendable { case apple, openaiCompatible, anthropic, claudeCLI, codexCLI }
    public var provider: Provider
    public var baseURL: String?
    public var model: String?
    /// Keychain account holding the API key; keys are never stored in the config file.
    public var keyAccount: String?
    /// OpenAI-compatible: the model accepts images. Claude CLI: Claude may see screenshots while running tasks
    /// (`agentTools`). Screenshots are not scanned for card numbers or passwords before they are sent.
    public var vision: Bool?
    /// Uses the provider's native tool calling. Defaults to on for Anthropic and off for OpenAI-compatible servers,
    /// where support depends on the model.
    public var nativeTools: Bool?
    /// Claude CLI only, question answering only: Claude may search the index itself through Offload's read-only MCP
    /// server instead of only receiving excerpts.
    public var memoryTools: Bool?
    /// Claude CLI only: Claude runs the assistant's tasks itself, calling the assistant's tools back in the app. The
    /// app still enforces permissions, asks for approval and shows progress in the notch.
    public var agentTools: Bool?
    /// OpenAI-compatible only: false asks the server to answer without reasoning first (`reasoning_effort: none`), for
    /// models that think by default (Qwen3.5) used on short answers such as reading a notification.
    public var thinking: Bool?

    public static let apple = ModelProfile(provider: .apple)
    public init(provider: Provider, baseURL: String? = nil, model: String? = nil, keyAccount: String? = nil, vision: Bool? = nil, nativeTools: Bool? = nil, memoryTools: Bool? = nil, agentTools: Bool? = nil, thinking: Bool? = nil) {
        self.provider = provider; self.baseURL = baseURL; self.model = model; self.keyAccount = keyAccount; self.vision = vision; self.nativeTools = nativeTools; self.memoryTools = memoryTools; self.agentTools = agentTools
        self.thinking = thinking
    }

    /// Whether a model built from this profile runs on this Mac: the built-in one, or a server on localhost (the
    /// models' own `capabilities.isLocal`, known before one is built). Only such a model may be the intent model.
    public var runsOnThisMac: Bool {
        switch provider {
        case .apple: return true
        case .openaiCompatible: return baseURL.flatMap(URL.init(string:))?.isLoopbackHost ?? false
        case .anthropic, .claudeCLI, .codexCLI: return false
        }
    }
}

/// What the assistant (the notch's Do mode and `offload agent`) may do. By default it may look things up and operate
/// the Mac, and asks before anything irreversible.
public struct AgentSettings: Codable, Equatable, Sendable {
    /// Which tools run freely, require approval, or are refused (see `PermissionPolicy`).
    public var permissions = PermissionPolicy(mode: .act)
    /// Shows a plan first and acts only after the user approves it.
    public var planFirst = false
    /// Enables web search and page reading. Off by default: queries leave the Mac, and fetched pages are a
    /// prompt-injection vector.
    public var webTools = false
    public var webAllowedDomains: [String] = []
    public var webBlockedDomains: [String] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AgentSettings()
        permissions = try c.decodeIfPresent(PermissionPolicy.self, forKey: .permissions) ?? d.permissions
        planFirst = try c.decodeIfPresent(Bool.self, forKey: .planFirst) ?? d.planFirst
        webTools = try c.decodeIfPresent(Bool.self, forKey: .webTools) ?? d.webTools
        webAllowedDomains = try c.decodeIfPresent([String].self, forKey: .webAllowedDomains) ?? d.webAllowedDomains
        webBlockedDomains = try c.decodeIfPresent([String].self, forKey: .webBlockedDomains) ?? d.webBlockedDomains
    }
}

/// What the user enters about themselves on the Profile page. Included with every assistant request so it can use
/// their name, signature or address without searching. All fields are optional; an empty profile adds nothing.
public struct UserProfile: Codable, Equatable, Sendable {
    public var name = ""
    /// What the user likes to be called, if different from `name`.
    public var preferredName = ""
    public var email = ""
    public var phone = ""
    public var address = ""
    /// Job and workplace or school.
    public var occupation = ""
    /// In order of preference.
    public var languages = ""
    /// Anything else the assistant should always know.
    public var notes = ""
    /// Longer free-text portrait, typically pasted from ChatGPT's or Claude's memory (see `memoryQuestion`).
    public var summary = ""

    public init(name: String = "", preferredName: String = "", email: String = "", phone: String = "", address: String = "",
                occupation: String = "", languages: String = "", notes: String = "", summary: String = "") {
        self.name = name; self.preferredName = preferredName; self.email = email; self.phone = phone; self.address = address
        self.occupation = occupation; self.languages = languages; self.notes = notes; self.summary = summary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func field(_ key: CodingKeys) throws -> String { try c.decodeIfPresent(String.self, forKey: key) ?? "" }
        name = try field(.name); preferredName = try field(.preferredName); email = try field(.email); phone = try field(.phone)
        address = try field(.address); occupation = try field(.occupation); languages = try field(.languages); notes = try field(.notes)
        summary = try field(.summary)
    }

    /// Non-empty fields with their labels, in Profile page order.
    public var entries: [(label: String, value: String)] {
        [("Name", name), ("Preferred name", preferredName), ("Email", email), ("Phone", phone), ("Address", address),
         ("Occupation", occupation), ("Languages", languages), ("Other things to know", notes), ("Personal summary", summary)]
            .map { ($0.0, $0.1.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.1.isEmpty }
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// The profile as a prompt section, or nil when empty. Fields are truncated (see `promptLimit`) so long pasted
    /// text cannot crowd out the task.
    public var promptSection: String? {
        let lines = entries.map { entry -> String in
            let value = String(entry.value.prefix(Self.promptLimit[entry.label] ?? 300))
            return "- \(entry.label): " + value.replacingOccurrences(of: "\n", with: "\n  ")
        }
        guard !lines.isEmpty else { return nil }
        return "The user's profile (they wrote this themselves; use it when it helps, e.g. their name, how to sign, their address for a form):\n"
            + lines.joined(separator: "\n")
    }

    /// Per-label character limits in prompts; other fields get 300.
    static let promptLimit = ["Other things to know": 1_500, "Personal summary": 6_000]
    /// Maximum personal summary length that reaches the assistant untruncated.
    public static var summaryLimit: Int { promptLimit["Personal summary"]! }

    /// Question the user asks ChatGPT or Claude; the answer is pasted in as `summary`.
    public static let memoryQuestion = """
        Please write a summary of everything you know and remember about me, from your memory and our past \
        conversations: who I am, where I live, my work or studies, the people in my life, my interests and \
        preferences, how I like to write, and what I am working on or planning. Use short plain bullet points, in \
        the language I usually write to you in. Leave out passwords, card numbers and ID numbers.
        """

    /// Returns a URL that opens `assistant` ("chatgpt" or "claude") with `memoryQuestion` prefilled.
    public static func memoryQuestionURL(for assistant: String) -> URL? {
        let q = memoryQuestion.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        switch assistant {
        case "chatgpt": return URL(string: "https://chatgpt.com/?q=\(q)")
        case "claude": return URL(string: "https://claude.ai/new?q=\(q)")
        default: return nil
        }
    }
}

/// Which embedding model to use and how to reach it.
public struct EmbeddingProfile: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case appleContextual, appleSentence, openaiCompatible, hashing }
    public var kind: Kind
    public var baseURL: String?
    public var model: String?
    public var keyAccount: String?
    public static let `default` = EmbeddingProfile(kind: .appleContextual)
    public init(kind: Kind, baseURL: String? = nil, model: String? = nil, keyAccount: String? = nil) {
        self.kind = kind; self.baseURL = baseURL; self.model = model; self.keyAccount = keyAccount
    }
}

/// User configuration, stored as `config.json` in the support directory.
public struct OffloadConfig: Codable, Equatable, Sendable {
    public var folders: [String] = []
    public var imessageChats: [String] = []
    public var whatsappChats: [String] = []
    public var mailEnabled = false
    public var calendarEnabled = false
    public var appleNotesEnabled = false
    /// The SiYuan workspace's `data` folder; nil disables SiYuan.
    public var siyuanPath: String?
    public var gmailEnabled = false
    public var googleCalendarEnabled = false
    /// Model for answers, reply drafts, suggestions and the agent. Ingestion uses no language model.
    public var assistant: ModelProfile = .apple
    /// Model that reads notifications and the screen to tell whether to offer help and what the user will ask
    /// (`IntentRecognizer`); nil uses `assistant`. A small local one answers faster and keeps notifications on this Mac.
    public var intent: ModelProfile?
    public var embedding: EmbeddingProfile = .default
    /// Embedding for finding earlier cases like a new notification or screen (`IntentRetriever`); nil uses `embedding`.
    /// Changing it embeds only the kept contexts again, not the index.
    public var episodeEmbedding: EmbeddingProfile?
    /// Starts Ollama when a model or embedder set here is on it and it is not running: when the app opens, and when a
    /// request finds it down (`OllamaLauncher`).
    public var startOllama = true
    public var scheduleHour = 3
    /// Re-indexes files in chosen folders as they change while the app runs (see `LiveSync`); applies only to folders
    /// already read once.
    public var liveSync = true
    /// Onboarding progress, and whether it was finished or skipped.
    public var onboardingStep = 0
    public var onboardingCompleted = false
    /// MCP servers the assistant can use (see `MCPServerConfig`).
    public var mcpServers: [MCPServerConfig] = []
    public var agent = AgentSettings()
    public var profile = UserProfile()

    public init() {}

    /// Decodes leniently: missing keys (configs from older versions) take the defaults, which the synthesized decoder
    /// would reject. Unknown keys from older versions (`vaultPath`, `triage`, `knowledge`) are ignored.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = OffloadConfig()
        folders = try c.decodeIfPresent([String].self, forKey: .folders) ?? d.folders
        imessageChats = try c.decodeIfPresent([String].self, forKey: .imessageChats) ?? d.imessageChats
        whatsappChats = try c.decodeIfPresent([String].self, forKey: .whatsappChats) ?? d.whatsappChats
        mailEnabled = try c.decodeIfPresent(Bool.self, forKey: .mailEnabled) ?? d.mailEnabled
        calendarEnabled = try c.decodeIfPresent(Bool.self, forKey: .calendarEnabled) ?? d.calendarEnabled
        appleNotesEnabled = try c.decodeIfPresent(Bool.self, forKey: .appleNotesEnabled) ?? d.appleNotesEnabled
        siyuanPath = try c.decodeIfPresent(String.self, forKey: .siyuanPath)
        gmailEnabled = try c.decodeIfPresent(Bool.self, forKey: .gmailEnabled) ?? d.gmailEnabled
        googleCalendarEnabled = try c.decodeIfPresent(Bool.self, forKey: .googleCalendarEnabled) ?? d.googleCalendarEnabled
        assistant = try c.decodeIfPresent(ModelProfile.self, forKey: .assistant) ?? d.assistant
        intent = try c.decodeIfPresent(ModelProfile.self, forKey: .intent)
        embedding = try c.decodeIfPresent(EmbeddingProfile.self, forKey: .embedding) ?? d.embedding
        episodeEmbedding = try c.decodeIfPresent(EmbeddingProfile.self, forKey: .episodeEmbedding)
        startOllama = try c.decodeIfPresent(Bool.self, forKey: .startOllama) ?? d.startOllama
        scheduleHour = try c.decodeIfPresent(Int.self, forKey: .scheduleHour) ?? d.scheduleHour
        liveSync = try c.decodeIfPresent(Bool.self, forKey: .liveSync) ?? d.liveSync
        onboardingStep = try c.decodeIfPresent(Int.self, forKey: .onboardingStep) ?? d.onboardingStep
        onboardingCompleted = try c.decodeIfPresent(Bool.self, forKey: .onboardingCompleted) ?? d.onboardingCompleted
        mcpServers = try c.decodeIfPresent([MCPServerConfig].self, forKey: .mcpServers) ?? d.mcpServers
        agent = try c.decodeIfPresent(AgentSettings.self, forKey: .agent) ?? d.agent
        profile = try c.decodeIfPresent(UserProfile.self, forKey: .profile) ?? d.profile
    }
}

/// File locations. Defaults to `~/Library/Application Support/Offload`; `OFFLOAD_HOME` or an explicit `support`
/// relocates everything (database, config, logs), which development and tests use to avoid real user data.
public struct AppPaths: Sendable {
    public static let defaultDirectoryName = "Offload"
    public let support: URL

    public init(support: URL? = nil) {
        if let support { self.support = support; return }
        if let env = ProcessInfo.processInfo.environment["OFFLOAD_HOME"], !env.isEmpty {
            self.support = URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            self.support = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/\(Self.defaultDirectoryName)", isDirectory: true)
        }
    }

    public var database: URL { support.appendingPathComponent("offload.sqlite") }
    public var config: URL { support.appendingPathComponent("config.json") }
    public var logs: URL { support.appendingPathComponent("logs", isDirectory: true) }
    /// Samples of the user's writing, used for reply drafts (see `WritingStyle`).
    public var writingStyle: URL { support.appendingPathComponent("writing-style.md") }

    public func loadConfig() throws -> OffloadConfig {
        guard let data = try? Data(contentsOf: config) else { return OffloadConfig() }
        return try JSONDecoder().decode(OffloadConfig.self, from: data)
    }

    public func save(_ config: OffloadConfig) throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(config).write(to: self.config, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.config.path)
    }
}

/// Generic-password Keychain storage for API keys and tokens, readable only on this device while unlocked.
public enum Keychain {
    static let service = "dev.offload.keys"

    public static func set(_ secret: String, account: String) throws {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(secret.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw LLMError.unavailable("Keychain write failed (\(status))") }
    }

    public static func get(account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func delete(account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] as CFDictionary)
    }
}
