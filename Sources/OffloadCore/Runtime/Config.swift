import Foundation
import Security

public struct ModelProfile: Codable, Equatable, Sendable {
    public enum Provider: String, Codable, Sendable { case apple, openaiCompatible, anthropic, claudeCLI, codexCLI }
    public var provider: Provider
    public var baseURL: String?
    public var model: String?
    /// Keychain account holding the API key (keys never live in the config file).
    public var keyAccount: String?
    /// OpenAI-compatible: the model accepts images. Claude subscription: Claude may be shown screenshots while it carries
    /// out "Do" tasks (`agentTools`). Screenshots are not scanned for card numbers or passwords before they are sent.
    public var vision: Bool?
    /// Use the provider's native tool calling for the assistant. On by default for Anthropic; off
    /// for OpenAI-compatible servers, where support depends on the model (set it when yours has it).
    public var nativeTools: Bool?
    /// Claude subscription only, and only used for answering questions: Claude may search and read what
    /// Offload indexed itself, through Offload's read-only MCP server, instead of only being handed excerpts.
    public var memoryTools: Bool?
    /// Claude subscription only, assistant role: Claude carries out the assistant's tasks itself, calling the same
    /// tools the assistant has (search, web, connected apps, operating the Mac) back in the app, which still decides
    /// what runs, asks for approval and shows progress in the notch.
    public var agentTools: Bool?

    public static let apple = ModelProfile(provider: .apple)
    public init(provider: Provider, baseURL: String? = nil, model: String? = nil, keyAccount: String? = nil, vision: Bool? = nil, nativeTools: Bool? = nil, memoryTools: Bool? = nil, agentTools: Bool? = nil) {
        self.provider = provider; self.baseURL = baseURL; self.model = model; self.keyAccount = keyAccount; self.vision = vision; self.nativeTools = nativeTools; self.memoryTools = memoryTools; self.agentTools = agentTools
    }
}

/// What the assistant (the notch's Do mode and `offload agent`) may do. Defaults reproduce the
/// original behaviour: look things up, operate the Mac, ask before anything irreversible.
public struct AgentSettings: Codable, Equatable, Sendable {
    /// Which tools run freely, which ask, which are refused. See `PermissionPolicy`.
    public var permissions = PermissionPolicy(mode: .act)
    /// Look around and show a plan first; act only once the user approves it.
    public var planFirst = false
    /// Lets the assistant read web pages and search the web. Off by default: what it asks for
    /// leaves this Mac, and a page it reads is a way for someone else to talk to it.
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

/// What the user tells Offload about themselves on the Profile page. The assistant is given it with every request,
/// so it can address them by name, sign a reply, or fill in a form with their address without searching notes for it.
/// Every field is optional; an empty profile adds nothing to any prompt.
public struct UserProfile: Codable, Equatable, Sendable {
    public var name = ""
    /// What they like to be called, when that differs from the name.
    public var preferredName = ""
    public var email = ""
    public var phone = ""
    public var address = ""
    /// Job and where they work or study.
    public var occupation = ""
    /// The languages they write in, in order of preference.
    public var languages = ""
    /// Anything else the assistant should always know.
    public var notes = ""
    /// A longer portrait of the user, usually what ChatGPT or Claude remember about them, pasted in (see `memoryQuestion`).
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

    /// Each filled-in field with its label, in the order the Profile page shows them.
    public var entries: [(label: String, value: String)] {
        [("Name", name), ("Preferred name", preferredName), ("Email", email), ("Phone", phone), ("Address", address),
         ("Occupation", occupation), ("Languages", languages), ("Other things to know", notes), ("Personal summary", summary)]
            .map { ($0.0, $0.1.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.1.isEmpty }
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// The profile as a section of a prompt, or nil when nothing is filled in. Long free text is capped so a pasted
    /// essay cannot crowd out the task.
    public var promptSection: String? {
        let lines = entries.map { entry -> String in
            let value = String(entry.value.prefix(Self.promptLimit[entry.label] ?? 300))
            return "- \(entry.label): " + value.replacingOccurrences(of: "\n", with: "\n  ")
        }
        guard !lines.isEmpty else { return nil }
        return "The user's profile (they wrote this themselves; use it when it helps, e.g. their name, how to sign, their address for a form):\n"
            + lines.joined(separator: "\n")
    }

    /// How much of a free-text field goes into a prompt. Other fields get 300 characters.
    static let promptLimit = ["Other things to know": 1_500, "Personal summary": 6_000]
    /// How long a personal summary can be and still reach the assistant whole.
    public static var summaryLimit: Int { promptLimit["Personal summary"]! }

    /// The question the user asks ChatGPT or Claude, whose answer they paste in as their personal summary.
    public static let memoryQuestion = """
        Please write a summary of everything you know and remember about me, from your memory and our past \
        conversations: who I am, where I live, my work or studies, the people in my life, my interests and \
        preferences, how I like to write, and what I am working on or planning. Use short plain bullet points, in \
        the language I usually write to you in. Leave out passwords, card numbers and ID numbers.
        """

    /// Where to ask it, with the question already filled in where the site allows that.
    public static func memoryQuestionURL(for assistant: String) -> URL? {
        let q = memoryQuestion.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        switch assistant {
        case "chatgpt": return URL(string: "https://chatgpt.com/?q=\(q)")
        case "claude": return URL(string: "https://claude.ai/new?q=\(q)")
        default: return nil
        }
    }
}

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

public struct OffloadConfig: Codable, Equatable, Sendable {
    public var folders: [String] = []
    public var imessageChats: [String] = []
    public var whatsappChats: [String] = []
    public var mailEnabled = false
    public var calendarEnabled = false
    public var appleNotesEnabled = false
    /// The SiYuan workspace's `data` folder, when SiYuan should be read.
    public var siyuanPath: String?
    public var gmailEnabled = false
    public var googleCalendarEnabled = false
    /// Answers questions, drafts replies, prepares suggestions and runs the agent. Reading sources
    /// uses no model at all.
    public var assistant: ModelProfile = .apple
    public var embedding: EmbeddingProfile = .default
    public var scheduleHour = 3
    /// Keep the index following the chosen folders while the app runs (see `LiveSync`). Files are
    /// read and indexed as they change, but only in folders that have already been read once.
    public var liveSync = true
    /// The first-run guide: where the user is, and whether they have finished (or skipped) it.
    public var onboardingStep = 0
    public var onboardingCompleted = false
    /// Apps (MCP servers) the assistant can use. See `MCPServerConfig`.
    public var mcpServers: [MCPServerConfig] = []
    public var agent = AgentSettings()
    /// What the user wrote about themselves on the Profile page.
    public var profile = UserProfile()

    public init() {}

    /// Tolerant decoding: a config written by an older version simply lacks the newer keys, and the
    /// compiler-generated decoder would reject it instead of using the defaults above. Keys this
    /// version no longer has (`vaultPath`, `triage`, `knowledge`) are ignored.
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
        embedding = try c.decodeIfPresent(EmbeddingProfile.self, forKey: .embedding) ?? d.embedding
        scheduleHour = try c.decodeIfPresent(Int.self, forKey: .scheduleHour) ?? d.scheduleHour
        liveSync = try c.decodeIfPresent(Bool.self, forKey: .liveSync) ?? d.liveSync
        onboardingStep = try c.decodeIfPresent(Int.self, forKey: .onboardingStep) ?? d.onboardingStep
        onboardingCompleted = try c.decodeIfPresent(Bool.self, forKey: .onboardingCompleted) ?? d.onboardingCompleted
        mcpServers = try c.decodeIfPresent([MCPServerConfig].self, forKey: .mcpServers) ?? d.mcpServers
        agent = try c.decodeIfPresent(AgentSettings.self, forKey: .agent) ?? d.agent
        profile = try c.decodeIfPresent(UserProfile.self, forKey: .profile) ?? d.profile
    }
}

/// Where everything lives.
///
/// The default directory is `~/Library/Application Support/Offload`. `OFFLOAD_HOME` (or an
/// explicit `support`) relocates the whole installation — database, config and logs —
/// which is how development and tests run without touching real user data.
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
    /// Examples of how the user writes, for reply drafts (see `WritingStyle`).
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
