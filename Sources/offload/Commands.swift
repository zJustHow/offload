import Foundation
import OffloadCore

enum Commands {
    // MARK: - Setup

    static func doctor() async throws {
        let paths = AppPaths()
        out("Data directory : \(paths.support.path)")
        let cfg = try paths.loadConfig()
        out()
        let fm = AppleOnDeviceModel.availability
        out("\(fm.available ? "OK  " : "WARN") built-in on-device language model: \(fm.reason)")
        let probe = try await AppleContextualEmbedder().embed(["hello world", "你好世界"])
        out("\(probe[0] != nil ? "OK  " : "WARN") embeddings (English): \(probe[0] != nil ? "available" : "unavailable")")
        out("\(probe[1] != nil ? "OK  " : "WARN") embeddings (Chinese): \(probe[1] != nil ? "available" : "unavailable")")
        let fts = (try? Database.inMemory().exec("CREATE VIRTUAL TABLE t USING fts5(x, tokenize='trigram')")) != nil
        out("\(fts ? "OK  " : "FAIL") SQLite FTS5 with trigram tokenizer")
        out()
        out("\(ComputerPermissions.screenRecording ? "OK  " : "--  ") Screen Recording (needed for screen drafting and the agent)")
        out("\(ComputerPermissions.accessibility ? "OK  " : "--  ") Accessibility (needed for the agent to click and type)")
        let fmgr = FileManager.default
        out("\(fmgr.isReadableFile(atPath: IMessageConnector.defaultDatabase.path) ? "OK  " : "--  ") Messages database readable (needs Full Disk Access for this terminal/app)")
        out("\(fmgr.isReadableFile(atPath: MailConnector.defaultRoot.path) ? "OK  " : "--  ") Mail folder readable")
        out()
        out("assistant model : \(describe(cfg.assistant))")
        out("embeddings      : \(cfg.embedding.kind.rawValue)")
        out("reading sources : no model (items are indexed as they are)")
        out()
        let claude = await ClaudeCLIModel.authStatus()
        out("\(claude.loggedIn ? "OK  " : "--  ") Claude subscription (`claude` CLI): \(claude.loggedIn ? "logged in via \(claude.method ?? "?")" : claude.detail)")
        let codex = await CodexCLIModel.loginStatus()
        out("\(codex.loggedIn ? "OK  " : "--  ") ChatGPT subscription (`codex` CLI): \(codex.detail)")
        let g = await GoogleAuth().credentials()
        out("\(g != nil ? "OK  " : "--  ") Google: \(g != nil ? "signed in" : "not signed in (offload sources google login)")")
        out("nightly schedule: \(LaunchAgent.isInstalled ? "installed" : "not installed")")
    }

    static func describe(_ p: ModelProfile) -> String {
        switch p.provider {
        case .apple: return "Apple on-device"
        case .openaiCompatible: return "\(p.model ?? "?") @ \(p.baseURL ?? "?")"
        case .anthropic: return "Anthropic API \(p.model ?? "?")"
        case .claudeCLI: return "Claude subscription (claude CLI)\(p.model.map { " " + $0 } ?? "")\(p.memoryTools == true ? ", looks things up itself" : "")\(p.agentTools == true ? ", carries out tasks itself" : "")\(p.agentTools == true && p.vision == true ? ", sees screenshots" : "")"
        case .codexCLI: return "ChatGPT subscription (codex CLI)\(p.model.map { " " + $0 } ?? "")"
        }
    }

    static func status() throws {
        let rt = try Runtime()
        let c = try rt.store.counts()
        out("sources     : \(rt.config.folders.count) folder(s), \(rt.config.imessageChats.count) iMessage chat(s), \(rt.config.whatsappChats.count) WhatsApp chat(s), mail \(rt.config.mailEnabled ? "on" : "off"), calendar \(rt.config.calendarEnabled ? "on" : "off")")
        out("read        : \(c["survivor"] ?? 0) indexed, \(c["junk"] ?? 0) empty, \(c["failed"] ?? 0) failed (will retry)")
        out("indexed     : \(c["chunks"] ?? 0) chunks, \(c["vectors"] ?? 0) vectors")
        out("suggestions : \(try rt.store.cards().count) ready")
        out("profile     : \(rt.config.profile.isEmpty ? "empty (fill it in under Settings > Profile)" : "filled in")")
    }

    static func config(_ a: Args) throws {
        let paths = AppPaths()
        var cfg = try paths.loadConfig()
        switch a.positional.first {
        case "show", nil:
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            out(String(decoding: try enc.encode(cfg), as: UTF8.self))
            return
        case "model":
            let usage = "usage: config model <assistant|intent> --provider <apple|openai|ollama|lmstudio|anthropic|claude-cli|codex-cli> ... | config model intent --clear"
            guard a.positional.count >= 2 else { fail(usage) }
            let role = a.positional[1]
            guard role == "assistant" || role == "intent" else {
                fail("model roles: assistant (answers and tasks) and intent (reads notifications and the screen); reading sources uses no model")
            }
            if role == "intent", a.has("clear") {
                cfg.intent = nil
                try paths.save(cfg)
                out("No model reads notifications and the screen now, so double taps and notification offers are off (the assistant's model never reads them). Saved.")
                return
            }
            guard let provider = a.flags["provider"] else { fail(usage) }
            var profile: ModelProfile
            switch provider {
            case "apple": profile = .apple
            case "openai", "ollama", "lmstudio":
                profile = ModelProfile(provider: .openaiCompatible, baseURL: a.flags["base-url"] ?? (provider == "ollama" ? "http://localhost:11434/v1" : provider == "lmstudio" ? "http://localhost:1234/v1" : "https://api.openai.com/v1"), model: a.flags["model"], vision: a.has("vision"),
                                       thinking: a.has("no-thinking") ? false : nil)
                if profile.model == nil { fail("--model is required") }
            case "anthropic":
                profile = ModelProfile(provider: .anthropic, model: a.flags["model"])
                if profile.model == nil { fail("--model is required") }
            case "claude-cli":
                profile = ModelProfile(provider: .claudeCLI, model: a.flags["model"], vision: a.has("vision") ? true : nil, memoryTools: a.has("memory-tools") ? true : nil, agentTools: a.has("agent-tools") ? true : nil)
                if a.has("vision"), !a.has("agent-tools") { fail("--vision for claude-cli lets Claude see screenshots while it carries out tasks, so it needs --agent-tools") }
            case "codex-cli": profile = ModelProfile(provider: .codexCLI, model: a.flags["model"])
            default: fail("unknown provider '\(provider)' (apple, openai, ollama, lmstudio, anthropic, claude-cli, codex-cli)")
            }
            if a.has("key-stdin") {
                let account = "\(role)-\(provider)"
                guard let key = readLine(strippingNewline: true), !key.isEmpty else { fail("no key on stdin") }
                try Keychain.set(key, account: account)
                profile.keyAccount = account
            }
            if role == "intent" {
                // Only a model on this Mac reads notifications and the screen; nothing else stands in for it.
                guard profile.runsOnThisMac else {
                    fail("the model that reads notifications and the screen must run on this Mac: --provider apple, ollama or lmstudio, or openai with a --base-url on localhost")
                }
                cfg.intent = profile
                out("Notifications and the screen are now read by \(profile.model ?? provider); answers and tasks keep the assistant's model.")
            } else { cfg.assistant = profile }
        case "embedding":
            let usage = "usage: config embedding [--for episodes] --kind <apple-contextual|apple-sentence|hashing|openai> [--model M] [--base-url U] [--key-stdin] | config embedding --for episodes --clear"
            let forEpisodes: Bool
            switch a.flags["for"] {
            case nil: forEpisodes = false
            case "episodes": forEpisodes = true
            default: fail(usage)
            }
            if forEpisodes, a.has("clear") {
                cfg.episodeEmbedding = nil
                try paths.save(cfg)
                out("Earlier cases use the index's embedding again. Saved.")
                return
            }
            guard a.flags["kind"] != nil else { fail(usage) }
            var p = embeddingProfile(a)
            if p.kind == .openaiCompatible, a.has("key-stdin"), let key = readLine(strippingNewline: true), !key.isEmpty {
                let account = forEpisodes ? "episode-embedding" : "embedding"
                try Keychain.set(key, account: account); p.keyAccount = account
            }
            if forEpisodes {
                cfg.episodeEmbedding = p
                out("Earlier notification and screen cases will be embedded with it as the next prediction runs; the index is unchanged.")
            } else {
                cfg.embedding = p
                out("Embedding changed. Existing vectors belong to the old embedder; run `offload reset --yes` and a new cycle to re-index.")
            }
        default: fail("unknown config command")
        }
        try paths.save(cfg)
        out("Saved.")
    }

    /// The embedding profile `--kind`, `--model` and `--base-url` describe (an OpenAI-compatible one defaults to Ollama).
    static func embeddingProfile(_ a: Args) -> EmbeddingProfile {
        switch a.flags["kind"] {
        case "apple-contextual": return EmbeddingProfile(kind: .appleContextual)
        case "apple-sentence": return EmbeddingProfile(kind: .appleSentence)
        case "hashing": return EmbeddingProfile(kind: .hashing)
        case "openai":
            guard let model = a.flags["model"] else { fail("--model is required") }
            return EmbeddingProfile(kind: .openaiCompatible, baseURL: a.flags["base-url"] ?? "http://localhost:11434/v1", model: model)
        default: fail("unknown embedding kind '\(a.flags["kind"] ?? "")' (apple-contextual, apple-sentence, hashing, openai)")
        }
    }

    static func sources(_ a: Args) async throws {
        let paths = AppPaths()
        var cfg = try paths.loadConfig()
        let sub = a.positional.first ?? "list"
        switch sub {
        case "list":
            out("folders : " + (cfg.folders.isEmpty ? "(none)" : cfg.folders.joined(separator: ", ")))
            out("iMessage: \(cfg.imessageChats.count) chat(s)   WhatsApp: \(cfg.whatsappChats.count) chat(s)")
            out("mail    : \(cfg.mailEnabled ? "on" : "off")   calendar: \(cfg.calendarEnabled ? "on" : "off")   Apple Notes: \(cfg.appleNotesEnabled ? "on" : "off")")
            out("SiYuan  : \(cfg.siyuanPath ?? "off")")
            out("Google  : Gmail \(cfg.gmailEnabled ? "on" : "off"), Calendar \(cfg.googleCalendarEnabled ? "on" : "off")")
            return
        case "add-folder":
            guard a.positional.count >= 2 else { fail("usage: sources add-folder <path>") }
            let path = URL(fileURLWithPath: (a.positional[1] as NSString).expandingTildeInPath).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { fail("not a folder: \(path)") }
            if !cfg.folders.contains(path) { cfg.folders.append(path) }
        case "remove-folder":
            guard a.positional.count >= 2 else { fail("usage: sources remove-folder <path>") }
            let path = URL(fileURLWithPath: (a.positional[1] as NSString).expandingTildeInPath).standardizedFileURL.path
            cfg.folders.removeAll { $0 == path }
        case "chats":
            guard a.positional.count >= 2 else { fail("usage: sources chats <imessage|whatsapp>") }
            let chats = a.positional[1] == "imessage" ? try IMessageConnector.listChats() : try WhatsAppConnector.listChats()
            for c in chats.prefix(60) { out("\(c.id)\t\(c.name)\t\(c.isGroup ? "group" : "1:1")\t\(c.messageCount) messages") }
            return
        case "select":
            guard a.positional.count >= 3 else { fail("usage: sources select <imessage|whatsapp> <chat-id>...") }
            let ids = Array(a.positional.dropFirst(2))
            if a.positional[1] == "imessage" { cfg.imessageChats = ids } else if a.positional[1] == "whatsapp" { cfg.whatsappChats = ids } else { fail("unknown source") }
        case "mail": cfg.mailEnabled = a.positional.dropFirst().first == "on"
        case "calendar": cfg.calendarEnabled = a.positional.dropFirst().first == "on"
        case "notes": cfg.appleNotesEnabled = a.positional.dropFirst().first == "on"
        case "siyuan":
            guard let arg = a.positional.dropFirst().first else { fail("usage: sources siyuan <path-to-workspace/data | off>") }
            if arg == "off" { cfg.siyuanPath = nil } else {
                let path = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath).standardizedFileURL.path
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { fail("not a folder: \(path)") }
                cfg.siyuanPath = path
            }
        case "gmail": cfg.gmailEnabled = a.positional.dropFirst().first == "on"
        case "gcal": cfg.googleCalendarEnabled = a.positional.dropFirst().first == "on"
        case "google":
            try await google(a, &cfg)
            if a.positional.dropFirst().first == "status" || a.positional.dropFirst().first == "logout" { return }
        default: fail("unknown sources command")
        }
        try paths.save(cfg)
        out("Saved.")
    }

    /// `sources google login|logout|status`. Sign-in uses the user's own OAuth client (see README).
    static func google(_ a: Args, _ cfg: inout OffloadConfig) async throws {
        let auth = GoogleAuth()
        switch a.positional.dropFirst().first {
        case "status":
            if let c = await auth.credentials() {
                out("signed in; Gmail: \(c.scopes.contains(GoogleAuth.gmailScope) ? "yes" : "no"), Calendar: \(c.scopes.contains(GoogleAuth.calendarScope) ? "yes" : "no")")
            } else { out("not signed in") }
        case "logout":
            await auth.signOut(); cfg.gmailEnabled = false; cfg.googleCalendarEnabled = false
            try AppPaths().save(cfg); out("Signed out and removed the stored token. (Revoke access at https://myaccount.google.com/permissions to be thorough.)")
        case "login":
            guard let clientID = a.flags["client-id"] else {
                fail("usage: sources google login --client-id <id> [--client-secret-stdin] [--gmail] [--calendar]\n  Create a *Desktop app* OAuth client in your own Google Cloud project (enable the Gmail and/or Calendar API), see README.")
            }
            var secret = ProcessInfo.processInfo.environment["GOOGLE_CLIENT_SECRET"] ?? ""
            if a.has("client-secret-stdin") { secret = readLine(strippingNewline: true) ?? "" }
            guard !secret.isEmpty else { fail("provide the client secret with --client-secret-stdin or the GOOGLE_CLIENT_SECRET environment variable") }
            var scopes: [String] = []
            if a.has("gmail") || !a.has("calendar") { scopes.append(GoogleAuth.gmailScope) }
            if a.has("calendar") || !a.has("gmail") { scopes.append(GoogleAuth.calendarScope) }
            try await auth.signIn(clientID: clientID, clientSecret: secret, scopes: scopes, openURL: { url in
                err("Opening your browser to sign in to Google. If nothing opens, visit:\n\(url.absoluteString)\n")
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = [url.absoluteString]; try? p.run()
            })
            cfg.gmailEnabled = scopes.contains(GoogleAuth.gmailScope); cfg.googleCalendarEnabled = scopes.contains(GoogleAuth.calendarScope)
            out("Signed in. Reading enabled for:" + (cfg.gmailEnabled ? " Gmail" : "") + (cfg.googleCalendarEnabled ? " Calendar" : ""))
        default: fail("usage: sources google <login|logout|status>")
        }
    }

    // MARK: - Use

    static func cycle(_ a: Args, ingestOnly: Bool) async throws {
        if a.has("require-ac"), !Power.isOnACPower() { out("On battery power; skipping (--require-ac)."); return }
        let rt = try Runtime()
        let quiet = a.has("quiet")
        let showProgress: @Sendable (CycleProgress) -> Void = { p in err("  ... \(p.message)" + (p.total > 0 ? " \(p.done)/\(p.total)" : "")) }
        let progress: (@Sendable (CycleProgress) -> Void)? = quiet ? nil : showProgress
        let skipProactive: Bool = ingestOnly || a.has("no-proactive")
        let maxItems: Int? = a.flags["max"].flatMap { Int($0) }
        let report = await rt.runCycle(skipProactive: skipProactive, maxItemsPerSource: maxItems, progress: progress)
        let i = report.ingest
        out("read: \(i.listed) listed, \(i.skippedUpToDate) unchanged, \(i.survivors) indexed, \(i.junk) empty, \(i.failed) failed, \(i.deleted) removed")
        out("suggestions: \(report.cards)")
        for w in report.warnings { err("warning: \(w)") }
    }

    /// Keeps the index in sync with the chosen folders until interrupted, like the app's live sync setting.
    static func watch(_ a: Args) async throws {
        let rt = try Runtime()
        let quiet = a.flags["quiet-period"].flatMap(Double.init) ?? 5
        let sync = LiveSync(runtime: rt, quietPeriod: quiet) { r in
            out("synced: \(r.survivors) indexed, \(r.junk) empty, \(r.failed) failed, \(r.deleted) removed")
            for (bucket, error) in r.sourceErrors { err("warning: \(bucket): \(error)") }
        }
        guard sync.start() else { fail("no folder to watch. Add one with: offload sources add-folder <path>") }
        out("Watching \(rt.folderConnectors().map(\.root.path).joined(separator: ", ")). Changes are applied after \(Int(quiet))s of quiet. Ctrl-C to stop.")
        while true { try await Task.sleep(nanoseconds: 3_600 * 1_000_000_000) }
    }

    static func search(_ a: Args) async throws {
        let q = a.positional.joined(separator: " ")
        guard !q.isEmpty else { fail("usage: search <query> [--mode hybrid|lexical|exact|vector] [--limit N]") }
        let rt = try Runtime()
        var opts = SearchOptions()
        opts.limit = a.flags["limit"].flatMap(Int.init) ?? 8
        switch a.flags["mode"] ?? "hybrid" {
        case "hybrid": opts.mode = .hybrid
        case "lexical": opts.mode = .lexicalOnly
        case "exact": opts.mode = .exactOnly
        case "vector": opts.mode = .vectorOnly
        default: fail("--mode must be hybrid, lexical, exact or vector")
        }
        let hits = try await rt.memory.search(q, options: opts)
        if hits.isEmpty { out("(no results)"); return }
        for (n, h) in hits.enumerated() {
            let sig = h.signals
            let how = [sig.lexicalRank.map { "bm25#\($0)" }, sig.exactRank.map { "exact#\($0)" }, sig.vectorRank.map { "vec#\($0)" }].compactMap { $0 }.joined(separator: " ")
            let kind: String = h.source?.kind.rawValue ?? "item"
            let uri: String = h.source?.uri ?? ""
            out("\(n + 1). [\(kind)] \(h.title)  \(uri)  (\(how))")
            out("   \(h.snippet)")
        }
    }

    static func ask(_ a: Args) async throws {
        let q = a.positional.joined(separator: " ")
        guard !q.isEmpty else { fail("usage: ask <question>") }
        let rt = try Runtime()
        _ = try? rt.store.recordInstruction(q, surface: "offload.ask")
        let answer = try await MemoryQA(memory: rt.memory, model: rt.assistantModel, profile: rt.config.profile).ask(q)
        out(answer.text)
        if !answer.sources.isEmpty { out("\nSources:"); for s in answer.sources { out("  - \(s)") } }
    }

    static func draft(_ a: Args) async throws {
        let rt = try Runtime()
        _ = try? rt.store.recordInstruction(a.flags["instruction"] ?? "", surface: "offload.draft")
        var visible = ""
        var shot: Data?
        if a.has("screen") {
            let computer = MacComputerController()
            shot = try await computer.screenshot()
            visible = try OCR.recognize(imageData: shot!)
        } else {
            while let line = readLine(strippingNewline: false) { visible += line }
        }
        let style = rt.paths.writingStyle
        let drafter = ReplyDrafter(memory: rt.memory, model: rt.assistantModel, writingStyle: { WritingStyle.read(at: style) }, profile: rt.config.profile)
        let d = try await drafter.draft(visibleText: visible, screenshot: shot, instruction: a.flags["instruction"])
        out(d.text)
        if !d.usedItems.isEmpty { err("(used \(d.usedItems.count) source excerpt(s))") }
    }

    static func agent(_ a: Args) async throws {
        var task = a.positional.joined(separator: " ")
        guard !task.isEmpty else { fail("usage: agent <task> [--computer] [--yes] [--max-steps TURNS] [--mode M] [--plan] [--no-mcp] [--allow R] [--deny R] [--ask R]") }
        let rt = try Runtime()
        let auto = a.has("yes")
        let computer: ComputerController? = a.has("computer") ? MacComputerController() : nil
        if computer != nil, !ComputerPermissions.screenRecording || !ComputerPermissions.accessibility {
            err("The agent needs Screen Recording and Accessibility permission for this terminal. Run `offload doctor`.")
            ComputerPermissions.requestScreenRecording(); ComputerPermissions.requestAccessibility()
        }

        // Command-line rules extend the configured ones; a command-line `--mode` replaces the configured mode.
        var policy = rt.config.agent.permissions
        if let mode = a.flags["mode"] {
            guard let m = PermissionMode(rawValue: mode) else { fail("--mode must be one of: \(PermissionMode.allCases.map(\.rawValue).joined(separator: ", "))") }
            policy.mode = m
        }
        func rules(_ flag: String) -> [PermissionRule] { (a.flags[flag] ?? "").split(separator: ",").map { PermissionRule(String($0)) } }
        policy.allow += rules("allow"); policy.deny += rules("deny"); policy.ask += rules("ask")
        var overrides = AssistantOverrides()
        overrides.policy = policy
        if a.has("plan") { overrides.planFirst = true }
        overrides.useMCP = !a.has("no-mcp")
        // `/app:prompt arguments` runs a connected app's prompt template.
        if overrides.useMCP {
            do {
                if let expanded = try await rt.expandAppPrompt(task) { err("(\(task.split(separator: " ")[0]) expanded to \(expanded.count) characters)"); task = expanded }
            } catch { fail("\(error)") }
        }
        let episodeID = try? rt.store.recordInstruction(task, surface: "offload.do")
        // Marks a matching recent notification as a missed case (see `KnowledgeStore.linkSelfTask`).
        _ = try? rt.store.linkSelfTask(task)

        let (agent, notice) = await rt.makeAgent(
            computer: computer,
            confirm: { description in
                if auto { err("  (auto-approved) \(description)"); return true }
                err("\nThe assistant needs your approval:\n  \(description)\nAllow? [y/N] ")
                return (readLine() ?? "").lowercased().hasPrefix("y")
            },
            ask: { q in err("\nThe assistant asks: \(q)"); return readLine() },
            overrides: overrides)
        if let notice { err("Note: \(notice)") }
        let turns = a.flags["max-steps"].flatMap(Int.init) ?? 25
        // Only the first run is in the run log; continuing it is not recorded.
        func printer(recording: Bool) -> @Sendable (AgentEvent) -> Void {
            let recorder = recording ? AgentRunRecorder(store: rt.store, surface: "offload.do", episodeID: episodeID) : nil
            return { event in
                recorder?.handle(event)
                switch event {
                case .step(let n): err("[turn \(n)]")
                case .action(let act): err("  \(act.tool) \(act.args.summary(limit: 60))  — \(act.thought.prefix(120))")
                case .observation(let o): err("  → \(o.prefix(160).replacingOccurrences(of: "\n", with: " "))")
                case .todos(let items): err("  checklist: " + items.map { "\($0.status == .completed ? "[x]" : "[ ]") \($0.content)" }.joined(separator: "  "))
                default: break
                }
            }
        }
        var result = await agent.run(task: task, maxSteps: turns, onEvent: printer(recording: true))
        // At the turn limit, someone at the terminal may let it carry on for as many turns again.
        while result.status == .maxSteps, let continuation = result.continuation, isatty(0) != 0 {
            err("\nStopped after \(turns) turns: \(result.summary)\nKeep going for another \(turns)? [y/N] ")
            guard (readLine() ?? "").lowercased().hasPrefix("y") else { break }
            result = await agent.resume(continuation, maxSteps: turns, onEvent: printer(recording: false))
        }
        await rt.shutdownAssistantTools()
        out("\n\(result.status): \(result.summary)")
    }

    /// Lists the tools an assistant would have, with the access each requires.
    static func tools(_ a: Args) async throws {
        let rt = try Runtime()
        let registry = ToolRegistry([MemoryTools.searchMemory(rt.memory), MemoryTools.readItem(rt.memory)])
        if a.has("computer") { ComputerTools.make(computer: MacComputerController(), memory: rt.memory, vision: false).forEach { registry.register($0) } }
        let extras = await rt.assistantExtras()
        extras.tools.forEach { registry.register($0) }
        if let notice = extras.notice { err("Note: \(notice)") }
        await rt.shutdownAssistantTools()
        let policy = rt.config.agent.permissions
        out("permission mode: \(policy.mode.rawValue)   native tool calling: \(rt.assistantModel.capabilities.nativeTools ? "yes" : "no (JSON text protocol)")")
        out()
        for spec in registry.specs {
            let asks = spec.approval == .always ? "asks" : (policy.mode.covers(spec.tier) ? "runs" : "asks/refuses")
            out("\(spec.name.padding(toLength: 34, withPad: " ", startingAt: 0)) \(spec.tier.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)) \(asks.padding(toLength: 13, withPad: " ", startingAt: 0)) \(spec.description.prefix(70))")
        }
        out()
        out("\"runs\" = no question under the current mode; \"asks\" = the user is asked each time unless a rule allows it.")
    }

    /// Manages the apps (MCP servers) the assistant can use.
    static func apps(_ a: Args, raw: [String]) async throws {
        let paths = AppPaths()
        var cfg = try paths.loadConfig()
        func find(_ name: String?) -> Int {
            guard let name, let i = cfg.mcpServers.firstIndex(where: { $0.name == name || MCPNaming.normalize($0.name) == MCPNaming.normalize(name) }) else {
                fail("no app called '\(name ?? "")'. Run `offload apps list`.")
            }
            return i
        }
        switch a.positional.first ?? "list" {
        case "list":
            if cfg.mcpServers.isEmpty { out("No apps connected. Add one: offload apps add <name> -- <command> [args...]   or   offload apps add <name> --url https://…"); return }
            for s in cfg.mcpServers {
                var marks: [String] = []
                if s.isRemote { marks.append("HTTP"); if await MCPAuth.isSignedIn(s) { marks.append("signed in") } }
                if s.required { marks.append("required") }
                if s.readOnly { marks.append("read-only") }
                if !s.redactArguments { marks.append("arguments not redacted") }
                if s.allowSampling { marks.append("may ask the model") }
                if !s.roots.isEmpty { marks.append("\(s.roots.count) folder(s)") }
                out("\(s.enabled ? "on " : "off") \(s.name)  \(s.displayTarget)\(marks.isEmpty ? "" : "  [" + marks.joined(separator: ", ") + "]")")
            }
            return
        case "catalog":
            for category in MCPCatalogEntry.Category.allCases {
                out(category.title)
                for entry in MCPCatalog.entries(in: category) {
                    let added = cfg.mcpServers.contains(where: entry.matches) ? "  (added)" : ""
                    let access: String
                    switch entry.access {
                    case .signIn: access = "sign in"
                    case .ownClient: access = "your own OAuth app"
                    case .open: access = "no sign-in"
                    }
                    out("  \(entry.id.padding(toLength: 16, withPad: " ", startingAt: 0)) \(entry.name) — \(entry.summary) [\(access)]\(added)")
                }
            }
            out("\nAdd one: offload apps add <short name>, e.g. offload apps add notion")
            return
        case "add":
            guard a.positional.count >= 2 else { fail("usage: apps add <name> [options] -- <command> [args...]   or   apps add <name> --url <address> [options]   or   apps add <catalog name>") }
            // `apps add notion`: an app from the catalog, under its own name.
            let catalogEntry = a.positional.count == 2 && a.flags["url"] == nil ? MCPCatalog.entry(a.positional[1]) : nil
            let name = catalogEntry?.name ?? a.positional[1]
            guard !MCPNaming.normalize(name).isEmpty, !cfg.mcpServers.contains(where: { MCPNaming.normalize($0.name) == MCPNaming.normalize(name) }) else { fail("an app called '\(name)' already exists (or the name is empty)") }
            var server: MCPServerConfig
            if let url = a.flags["url"] ?? catalogEntry?.url {
                server = .remote(name: name, url: url)
                for header in values(of: "header", in: raw) {
                    guard let colon = header.firstIndex(of: ":") else { fail("--header takes 'Name: value' (a value may end in keychain:<account>)") }
                    server.headers[header[..<colon].trimmingCharacters(in: .whitespaces)] = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                if let clientID = a.flags["client-id"] {
                    server.oauth = MCPOAuthSettings(clientID: clientID, clientSecret: a.flags["client-secret"], scopes: (a.flags["scope"] ?? "").split(separator: " ").map(String.init))
                } else if let scope = a.flags["scope"] {
                    server.oauth = MCPOAuthSettings(clientID: "", scopes: scope.split(separator: " ").map(String.init))
                }
            } else {
                guard a.positional.count >= 3 else { fail("usage: apps add <name> [options] -- <command> [args...]") }
                var env: [String: String] = [:]
                for pair in (a.flags["env"] ?? "").split(separator: ",") {
                    let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                    guard kv.count == 2 else { fail("--env takes KEY=value pairs (a value of keychain:<account> is read from the Keychain)") }
                    env[kv[0]] = kv[1]
                }
                server = MCPServerConfig(name: name, command: a.positional[2], args: Array(a.positional.dropFirst(3)), env: env)
            }
            server.required = a.has("required"); server.readOnly = a.has("read-only"); server.redactArguments = !a.has("no-redact")
            server.allowSampling = a.has("sampling"); server.allowElicitation = !a.has("no-elicitation")
            server.roots = values(of: "root", in: raw).map { ($0 as NSString).expandingTildeInPath }
            if let t = a.flags["timeout"].flatMap(Double.init) { server.timeoutSeconds = t }
            if let list = a.flags["tools"] { server.allowedTools = list.split(separator: ",").map(String.init) }
            if let problem = server.problem { fail("'\(name)' can't be added: \(problem)") }
            if case .ownClient(let console)? = catalogEntry?.access, (server.oauth?.clientID ?? "").isEmpty {
                let secret = "\(catalogEntry!.id)-secret"
                fail("""
                \(name) does not register apps itself, so it needs an OAuth app of your own:
                  1. Create one at \(console) with the redirect address \(MCPOAuthClient.ownClientRedirect)
                  2. Store its secret:   echo -n SECRET | offload apps secret \(secret)
                  3. Add it:             offload apps add \(catalogEntry!.id) --client-id ID --client-secret keychain:\(secret)
                """)
            }
            cfg.mcpServers.append(server)
            out("Added '\(name)'. Its tools ask for approval before they run, unless you pass --read-only or allow them: offload config / agent --allow 'mcp__\(MCPNaming.normalize(name))__*'")
            if server.isRemote, catalogEntry?.access != .open { out("Sign in: offload apps login \(MCPNaming.normalize(name))") }
        case "remove":
            guard a.positional.count >= 2 else { fail("usage: apps remove <name>") }
            let i = find(a.positional[1])
            await MCPAuth.forget(cfg.mcpServers[i])
            cfg.mcpServers.remove(at: i)
        case "enable", "disable":
            guard a.positional.count >= 2 else { fail("usage: apps \(a.positional[0]) <name>") }
            cfg.mcpServers[find(a.positional[1])].enabled = a.positional[0] == "enable"
        case "login":
            let server = cfg.mcpServers[find(a.positional.dropFirst().first)]
            guard server.isRemote else { fail("'\(server.name)' runs on this Mac and needs no sign-in") }
            err("Opening the sign-in page in your browser…")
            do { try await MCPAuth.signIn(server, openURL: { url in openInBrowser(url) }) } catch { fail("\(error)") }
            out("Signed in to \(server.name).")
            return
        case "logout":
            let server = cfg.mcpServers[find(a.positional.dropFirst().first)]
            await MCPAuth.signOut(server)
            out("Signed out of \(server.name).")
            return
        case "secret":
            // Stores a value for `keychain:<account>` references, read from stdin so it stays out of shell history.
            guard a.positional.count >= 2 else { fail("usage: echo -n VALUE | apps secret <account>") }
            let value = (readLine(strippingNewline: true) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { fail("no value on stdin") }
            try Keychain.set(value, account: a.positional[1])
            out("Stored. Refer to it as keychain:\(a.positional[1])")
            return
        case "prompts":
            let selected = a.positional.count >= 2 ? [cfg.mcpServers[find(a.positional[1])]] : cfg.mcpServers.filter(\.enabled)
            for s in selected {
                let result = await MCPClientManager.check(s)
                if let failure = result.failure { out("\(s.name): \(failure.message)"); continue }
                if result.prompts.isEmpty { out("\(s.name): no prompts"); continue }
                for p in result.prompts {
                    let arguments = p.arguments.map { $0.required ? "\($0.name)=…" : "[\($0.name)=…]" }.joined(separator: " ")
                    out("/\(MCPNaming.normalize(s.name)):\(p.name) \(arguments)\(p.description.isEmpty ? "" : "  — \(p.description.prefix(80))")")
                }
            }
            return
        case "test":
            let selected = a.positional.count >= 2 ? [cfg.mcpServers[find(a.positional[1])]] : cfg.mcpServers
            guard !selected.isEmpty else { fail("no apps connected") }
            for s in selected {
                let report = await MCPClientManager.check(s)
                if let failure = report.failure {
                    out("FAIL \(s.name) (\(failure.phase.rawValue)): \(failure.message)")
                    if failure.needsSignIn { out("       sign in: offload apps login \(s.name)") }
                    continue
                }
                var extras: [String] = []
                if let v = report.protocolVersion { extras.append("MCP \(v)") }
                if !report.prompts.isEmpty { extras.append("\(report.prompts.count) prompt(s)") }
                if let n = report.resourceCount { extras.append("\(n) document(s)") }
                out("OK   \(s.name): \(report.tools.count) tool(s)\(extras.isEmpty ? "" : ", " + extras.joined(separator: ", "))")
                for t in report.tools { out("       \(t.name)  [\(t.tier.rawValue)\(t.asks ? ", asks" : "")]  \(t.description.prefix(60))") }
                for w in report.warnings { out("       warning: \(w)") }
                for line in report.serverLog.suffix(5) { out("       log: \(line)") }
            }
            return
        default: fail("usage: apps [list | catalog | add | remove | enable | disable | test | login | logout | prompts | secret]")
        }
        try paths.save(cfg)
        out("Saved.")
    }

    /// Every value given for a repeatable `--flag value`, in order (the parser keeps only the last).
    static func values(of flag: String, in raw: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < raw.count, raw[i] != "--" {
            if raw[i] == "--\(flag)", i + 1 < raw.count { out.append(raw[i + 1]); i += 2 } else { i += 1 }
        }
        return out
    }

    static func openInBrowser(_ url: URL) {
        err("If it does not open, visit:\n  \(url.absoluteString)")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [url.absoluteString]
        try? p.run()
    }

    static func suggestions(_ a: Args) throws {
        let rt = try Runtime()
        switch a.positional.first ?? "list" {
        case "list":
            let cards = try rt.store.cards()
            if cards.isEmpty { out("No suggestions. Run `offload cycle`."); return }
            for c in cards {
                out("[\(c.id)] \(c.title)  (\(c.kind.rawValue), confidence \(c.confidence.rawValue))")
                out("  why: \(c.why)")
                out("  \(c.preparedContent.replacingOccurrences(of: "\n", with: "\n  "))")
                if !c.sources.isEmpty { out("  sources: \(c.sources.joined(separator: ", "))") }
                out()
            }
        case "dismiss", "done":
            guard a.positional.count >= 2 else { fail("usage: suggestions \(a.positional[0]) <id>") }
            // `done <id> <text>`: the text actually sent after editing; only that is kept, not the original draft.
            let sent = a.positional.dropFirst(2).joined(separator: " ")
            try rt.store.setCardStatus(id: a.positional[1], status: a.positional[0] == "dismiss" ? "dismissed" : "done", finalText: sent.isEmpty ? nil : sent)
            out("OK")
        default: fail("usage: suggestions [list|dismiss <id>|done <id>]")
        }
    }

    static func mcp(_ a: Args) async throws {
        // `--host <socket>`: relays tool calls to the Offload app or command running the task, instead of serving the
        // index (launched by `claude`). The token is passed in the environment, never on the command line.
        if let socket = a.flags["host"] {
            guard let token = ProcessInfo.processInfo.environment["OFFLOAD_HOST_TOKEN"], !token.isEmpty else { fail("OFFLOAD_HOST_TOKEN is not set") }
            err("offload mcp: relaying tool calls to the running Offload task")
            await MCPBridge(client: try ToolHostClient(socketPath: socket, token: token)).runStdio()
            return
        }
        let rt = try Runtime()
        err("offload mcp: serving the index at \(rt.paths.database.path) on stdio")
        await MCPServer(memory: rt.memory, profile: rt.config.profile).runStdio()
    }

    static func eval() async throws {
        let apple = AppleSentenceEmbedder(), ctx = AppleContextualEmbedder(), hash = HashingEmbedder()
        let rows = try await RetrievalEval().run(configs: [
            .init(label: "lexical (BM25)", embedder: nil, mode: .lexicalOnly),
            .init(label: "exact (trigram) only", embedder: nil, mode: .exactOnly),
            .init(label: "vector: apple sentence", embedder: apple, mode: .vectorOnly),
            .init(label: "vector: apple contextual", embedder: ctx, mode: .vectorOnly),
            .init(label: "HYBRID: hashing", embedder: hash, mode: .hybrid),
            .init(label: "HYBRID: apple sentence", embedder: apple, mode: .hybrid),
            .init(label: "HYBRID: apple contextual", embedder: ctx, mode: .hybrid),
        ])
        out("Synthetic corpus: \(EvalCorpus.docs.count) documents, \(EvalCorpus.queries.count) queries. A regression harness, not a benchmark.\n")
        out(RetrievalEval.format(rows))
    }

    static func schedule(_ a: Args) throws {
        let paths = AppPaths()
        switch a.positional.first {
        case "install":
            let cfg = try paths.loadConfig()
            let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
            let absolute = exe.hasPrefix("/") ? exe : FileManager.default.currentDirectoryPath + "/" + exe
            var env: [String: String] = [:]
            if let home = ProcessInfo.processInfo.environment["OFFLOAD_HOME"] { env["OFFLOAD_HOME"] = home }
            try LaunchAgent.install(executable: absolute, hour: cfg.scheduleHour, logDir: paths.logs.path, environment: env)
            out("Installed: the cycle runs daily at \(String(format: "%02d:00", cfg.scheduleHour)) while the Mac is awake and plugged in.")
            out("launchd does not wake a sleeping Mac. To also wake it each night, run this yourself (needs your password):")
            out("  \(LaunchAgent.wakeCommand(hour: cfg.scheduleHour))")
        case "uninstall":
            try LaunchAgent.uninstall()
            out("Removed. (If you set a wake schedule, clear it with: sudo pmset repeat cancel)")
        case "status", nil: out(LaunchAgent.isInstalled ? "installed (\(LaunchAgent.plistURL.path))" : "not installed")
        default: fail("usage: schedule <install|uninstall|status>")
        }
    }

    static func reset(_ a: Args) throws {
        guard a.has("yes") else { fail("this deletes the search index and read-state (not your source files). Re-run with --yes.") }
        let paths = AppPaths()
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: paths.database.path + suffix) }
        out("Index deleted. Your source files were not touched.")
    }
}
