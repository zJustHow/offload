import AppKit
import OffloadCore
import OffloadUI
import SwiftUI

// MARK: - Apps

/// Settings › Apps: the MCP servers the assistant can use (programs on this Mac and web addresses), each with its
/// status, sign-in and an on/off switch, and an editor for adding or changing one.
struct AppsTab: View {
    @ObservedObject var model: AppModel
    @State private var editing: AppDraft?
    @State private var browsing = false

    var body: some View {
        if let draft = Binding($editing) {
            AppEditor(model: model, draft: draft, close: { editing = nil })
        } else if browsing {
            AppCatalogView(model: model, customize: { draft in browsing = false; editing = draft }, close: { browsing = false })
        } else {
            list
        }
    }

    private var list: some View {
        Form {
            Section {
                if model.config.mcpServers.isEmpty {
                    note("Apps give the assistant more tools: your calendar, a code host, a database, a design tool. Anything that offers an MCP server works, whether a program on this Mac or a web address.")
                }
                ForEach(model.config.mcpServers, id: \.name) { server in
                    AppRow(model: model, server: server, edit: { editing = AppDraft(server) })
                }
                HStack {
                    Button("Add app…") { browsing = true }
                    Spacer()
                    if !model.config.mcpServers.isEmpty { Button("Check all") { model.checkAllApps() }.buttonStyle(PlainLinkButtonStyle()) }
                }
            }
            Section("Good to know") {
                note("An app's tools that change things ask you before each use, unless you mark the app as read-only. What the assistant sends to an app has personal details such as card and phone numbers removed, unless you turn that off for it.")
                note("Type /app:prompt in the notch to run one of an app's prompt templates, for example /github:review-pr number=12.")
            }
        }
        .task {
            #if DEBUG
            if let name = ProcessInfo.processInfo.environment["OFFLOAD_DEBUG_APP_EDITOR"] {
                if name == "catalog" { browsing = true }
                else if name.hasPrefix("catalog:"), let entry = MCPCatalog.entry(String(name.dropFirst("catalog:".count))) { editing = AppDraft(entry) }
                else { editing = name == "new" ? AppDraft() : model.config.mcpServers.first { $0.name == name }.map(AppDraft.init) }
            }
            #endif
            await model.refreshAppSignIns()
            for server in model.config.mcpServers where server.enabled && model.appChecks[server.name] == nil { model.checkApp(server) }
        }
    }
}

/// One app: status, what it is, and its actions.
private struct AppRow: View {
    @ObservedObject var model: AppModel
    let server: MCPServerConfig
    let edit: () -> Void
    @State private var signInError: String?

    private var check: MCPCheckResult? { model.appChecks[server.name] }
    private var busy: Bool { model.appBusy.contains(server.name) }
    private var signedIn: Bool { model.appSignedIn.contains(server.name) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusDot(status).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(server.name)
                    if server.isRemote { Tag("Web") }
                    if signedIn { Tag("Signed in") }
                }
                Text(server.displayTarget).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text(signInError ?? summary).font(.caption).foregroundStyle(signInError == nil && check?.failure == nil ? Theme.tertiary : Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    if server.isRemote, server.enabled, !busy, !signedIn, check?.failure?.needsSignIn == true { Button("Sign in") { signIn() } }
                    if server.enabled, !busy { Button("Check") { model.checkApp(server) }.buttonStyle(PlainLinkButtonStyle()) }
                    Button("Edit", action: edit).buttonStyle(PlainLinkButtonStyle())
                    if server.isRemote, signedIn, !busy { Button("Sign out") { Task { await model.signOutApp(server) } }.buttonStyle(PlainLinkButtonStyle()) }
                    if busy { ProgressView().controlSize(.small) }
                }
                .font(.caption)
                .padding(.top, 4)
            }
            Spacer(minLength: 8)
            PillSwitch(isOn: Binding(get: { server.enabled }, set: { model.setAppEnabled(server.name, $0) }), label: server.name)
        }
    }

    private var status: HealthStatus {
        guard server.enabled else { return .optional }
        guard let check else { return .optional }
        return check.ok ? .ok : .needsAction
    }

    private var summary: String {
        guard server.enabled else { return "Off" }
        if busy { return "Checking…" }
        guard let check else { return "Not checked yet" }
        if let failure = check.failure { return failure.needsSignIn ? "Needs you to sign in" : failure.message }
        var parts = ["\(check.tools.count) tool\(check.tools.count == 1 ? "" : "s")"]
        let asking = check.tools.filter(\.asks).count
        if asking > 0 { parts.append("\(asking) ask first") }
        if !check.prompts.isEmpty { parts.append("\(check.prompts.count) prompt\(check.prompts.count == 1 ? "" : "s")") }
        if let documents = check.resourceCount { parts.append("\(documents) document\(documents == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    private func signIn() {
        signInError = nil
        Task { signInError = await model.signInApp(server) }
    }
}

private struct Tag: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Color.white.opacity(0.08)))
    }
}

// MARK: - Editor

/// The editor's fields, as typed; `config` turns them into an app's settings.
struct AppDraft {
    var original: String?
    /// The catalog entry this app is being added from, whose setup steps the editor shows.
    var catalog: MCPCatalogEntry?
    var name = ""
    var remote = false
    var commandLine = ""
    var environment = ""
    var url = ""
    var headers = ""
    /// A token typed here; saved to the Keychain, never shown again.
    var token = ""
    var tokenAccount: String?
    var clientID = ""
    var clientSecret = ""
    var secretRef: String?
    var scopes = ""
    var readOnly = false
    var redact = true
    var required = false
    var allowedTools = ""
    var timeout = "60"
    var roots: [String] = []
    var sampling = false
    var elicitation = true
    var enabled = true

    init() {}

    /// A new app from the catalog.
    init(_ entry: MCPCatalogEntry) {
        self.init(entry.config())
        original = nil
        catalog = entry
    }

    init(_ c: MCPServerConfig) {
        original = c.name; name = c.name; remote = c.isRemote; enabled = c.enabled
        commandLine = c.isRemote ? "" : c.displayTarget
        environment = c.env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        url = c.url ?? ""
        var headers = c.headers
        // A token saved from this editor shows as "saved", not as its header.
        if let auth = headers.first(where: { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame }),
           auth.value.hasPrefix("Bearer \(MCPSecrets.prefix)") {
            tokenAccount = String(auth.value.dropFirst("Bearer \(MCPSecrets.prefix)".count))
            headers[auth.key] = nil
        }
        self.headers = headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        clientID = c.oauth?.clientID ?? ""; secretRef = c.oauth?.clientSecret; scopes = (c.oauth?.scopes ?? []).joined(separator: " ")
        readOnly = c.readOnly; redact = c.redactArguments; required = c.required
        allowedTools = (c.allowedTools ?? []).joined(separator: ", ")
        timeout = c.timeoutSeconds == c.timeoutSeconds.rounded() ? String(Int(c.timeoutSeconds)) : String(c.timeoutSeconds)
        roots = c.roots; sampling = c.allowSampling; elicitation = c.allowElicitation
    }

    /// The app's settings. With `saving`, typed secrets become Keychain references (the caller stores them);
    /// without, they are used as typed, so a check works before anything is saved.
    func config(saving: Bool) throws -> MCPServerConfig {
        let name = self.name.trimmingCharacters(in: .whitespaces)
        var c = MCPServerConfig(name: name)
        c.enabled = enabled
        if remote {
            c.transport = .http
            c.url = url.trimmingCharacters(in: .whitespaces)
            for line in headers.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                guard let colon = line.firstIndex(of: ":") else { throw DraftError("A header needs “Name: value”: \(line)") }
                c.headers[line[..<colon].trimmingCharacters(in: .whitespaces)] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let typedToken = token.trimmingCharacters(in: .whitespaces)
            if !typedToken.isEmpty {
                c.headers["Authorization"] = saving ? "Bearer \(MCPSecrets.prefix)\(AppModel.appTokenAccount(name))" : "Bearer \(typedToken)"
            } else if let tokenAccount {
                c.headers["Authorization"] = "Bearer \(MCPSecrets.prefix)\(tokenAccount)"
            }
            let id = clientID.trimmingCharacters(in: .whitespaces)
            let scopeList = scopes.split(whereSeparator: \.isWhitespace).map(String.init)
            if !id.isEmpty || !scopeList.isEmpty {
                let typedSecret = clientSecret.trimmingCharacters(in: .whitespaces)
                let secret: String? = typedSecret.isEmpty ? secretRef : (saving ? MCPSecrets.prefix + AppModel.appClientSecretAccount(name) : typedSecret)
                c.oauth = MCPOAuthSettings(clientID: id, clientSecret: id.isEmpty ? nil : secret, scopes: scopeList)
            }
        } else {
            let words = Self.split(commandLine)
            c.command = words.first ?? ""
            c.args = Array(words.dropFirst())
            for line in environment.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                let kv = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard kv.count == 2, !kv[0].isEmpty else { throw DraftError("An environment line needs KEY=value: \(line)") }
                c.env[kv[0]] = kv[1]
            }
        }
        c.readOnly = readOnly; c.redactArguments = redact; c.required = required
        let tools = allowedTools.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        c.allowedTools = tools.isEmpty ? nil : tools
        guard let seconds = Double(timeout.trimmingCharacters(in: .whitespaces)), seconds >= 1, seconds <= 3_600 else { throw DraftError("The timeout is a number of seconds between 1 and 3600.") }
        c.timeoutSeconds = seconds
        c.roots = roots; c.allowSampling = sampling; c.allowElicitation = elicitation
        if let problem = c.problem { throw DraftError("This app can't be used: \(problem).") }
        return c
    }

    /// Splits a command line like a shell would for words: quotes group, a backslash escapes, `~/` is the home folder.
    static func split(_ line: String) -> [String] {
        var words: [String] = [], current = "", quote: Character?, escaped = false, started = false
        for ch in line {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\", quote != "'" { escaped = true; started = true; continue }
            if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
                continue
            }
            if ch == "\"" || ch == "'" { quote = ch; started = true; continue }
            if ch.isWhitespace {
                if started { words.append(current); current = ""; started = false }
                continue
            }
            current.append(ch); started = true
        }
        if started { words.append(current) }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return words.map { $0 == "~" ? home : $0.hasPrefix("~/") ? home + $0.dropFirst() : $0 }
    }
}

struct DraftError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private struct AppEditor: View {
    @ObservedObject var model: AppModel
    @Binding var draft: AppDraft
    let close: () -> Void
    @State private var problem: String?
    @State private var checking = false
    @State private var result: MCPCheckResult?
    @State private var signingIn = false
    @State private var confirmRemove = false

    var body: some View {
        Form {
            if let entry = draft.catalog, case .ownClient(let console) = entry.access {
                Section("Set up \(entry.name)") {
                    note("\(entry.name) does not register apps itself. In its developer settings, create an OAuth app for Offload with the redirect address below, then enter the app's client ID and secret under Sign-in and save. You then sign in from the app's row.")
                    HStack {
                        Text(MCPOAuthClient.ownClientRedirect).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        Spacer()
                        Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(MCPOAuthClient.ownClientRedirect, forType: .string) }
                            .buttonStyle(PlainLinkButtonStyle())
                        if let url = URL(string: console) { Button("Open developer settings") { NSWorkspace.shared.open(url) } }
                    }
                }
            }
            Section(draft.original.map { "Edit \u{201C}\($0)\u{201D}" } ?? (draft.catalog.map { "Add \($0.name)" } ?? "Add an app")) {
                field("Name", $draft.name, prompt: "e.g. GitHub")
                Picker("Connects to", selection: $draft.remote) {
                    Text("A program on this Mac").tag(false)
                    Text("A web address").tag(true)
                }
                if draft.remote {
                    field("Address", $draft.url, prompt: "https://example.com/mcp")
                    field("API key or token", $draft.token, prompt: draft.tokenAccount == nil ? "Leave empty to sign in instead" : "Saved in your Keychain", secure: true)
                    field("Other headers", $draft.headers, prompt: "Name: value, one per line", lines: 1...3)
                    note("Leave the key empty for apps you sign in to: Offload opens the sign-in page in your browser and keeps the token in your Keychain.")
                } else {
                    field("Command", $draft.commandLine, prompt: "npx -y @modelcontextprotocol/server-filesystem ~/Documents")
                    field("Environment", $draft.environment, prompt: "KEY=value, one per line", lines: 1...3)
                    note("The program runs in an empty folder with only these variables. A value written keychain:<name> is read from your Keychain when it starts.")
                }
            }
            if draft.remote {
                Section("Sign-in (OAuth)") {
                    field("Client ID", $draft.clientID, prompt: "Only if the app gave you one")
                    if !draft.clientID.isEmpty {
                        field("Client secret", $draft.clientSecret, prompt: draft.secretRef == nil ? "Optional" : "Saved in your Keychain", secure: true)
                    }
                    field("Scopes", $draft.scopes, prompt: "Optional, separated by spaces")
                    note(draft.clientID.isEmpty
                         ? "Most apps register Offload themselves the first time you sign in, so these usually stay empty."
                         : "Register \(MCPOAuthClient.ownClientRedirect) as the OAuth app's redirect address.")
                }
            }
            Section("Permissions") {
                Toggle("Its tools only read: run them without asking", isOn: $draft.readOnly)
                Toggle("Remove personal details from what is sent to it", isOn: $draft.redact)
                Toggle("Required: offer no apps at all when this one fails", isOn: $draft.required)
                field("Only these tools", $draft.allowedTools, prompt: "All; or names separated by commas")
                field("Timeout (seconds)", $draft.timeout, prompt: "60")
            }
            Section("What it may ask for") {
                Toggle("Ask you questions (shown in the notch)", isOn: $draft.elicitation)
                Toggle("Ask the assistant model to write something (you approve each time)", isOn: $draft.sampling)
                ForEach(draft.roots, id: \.self) { root in
                    HStack {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                        Text(root).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Remove") { draft.roots.removeAll { $0 == root } }.buttonStyle(PlainLinkButtonStyle())
                    }
                }
                Button("Name a folder it works in…") { pickRoots() }
                note("Folders are only named to the app, so it knows where to work; that does not give it access. A program on this Mac can already read what you can.")
            }
            Section {
                HStack {
                    Button("Save") { save() }.disabled(draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button(checking ? "Checking…" : "Check") { check() }.disabled(checking)
                    Button("Cancel", action: close).buttonStyle(PlainLinkButtonStyle())
                    Spacer()
                    if draft.original != nil { Button("Remove…", role: .destructive) { confirmRemove = true } }
                }
                if let problem { Text(problem).font(.callout).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true) }
                if let result { CheckSummary(result: result, signingIn: signingIn, signIn: signIn) }
            }
        }
        .confirmationDialog("Remove \u{201C}\(draft.original ?? "")\u{201D}?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { remove() }
        } message: {
            Text("The assistant can no longer use its tools. Its sign-in and any key saved for it are removed from your Keychain.")
        }
    }

    private func save() {
        problem = nil
        do {
            let server = try draft.config(saving: true)
            // Secrets typed here go to the Keychain under the app's own accounts.
            let token = draft.token.trimmingCharacters(in: .whitespaces)
            if draft.remote, !token.isEmpty { try Keychain.set(token, account: AppModel.appTokenAccount(server.name)) }
            let secret = draft.clientSecret.trimmingCharacters(in: .whitespaces)
            if draft.remote, !secret.isEmpty, !draft.clientID.isEmpty { try Keychain.set(secret, account: AppModel.appClientSecretAccount(server.name)) }
            if let error = model.saveApp(server, replacing: draft.original) { problem = error; return }
            close()
        } catch { problem = "\(error)" }
    }

    private func check() {
        problem = nil
        result = nil
        let server: MCPServerConfig
        do { server = try draft.config(saving: false) } catch { problem = "\(error)"; return }
        checking = true
        Task {
            result = await MCPClientManager.check(server)
            checking = false
        }
    }

    private func signIn() {
        guard let server = try? draft.config(saving: false) else { return }
        signingIn = true
        Task {
            if let error = await model.signInApp(server) { problem = error } else { result = await MCPClientManager.check(server) }
            signingIn = false
        }
    }

    private func remove() {
        guard let name = draft.original, let server = model.config.mcpServers.first(where: { $0.name == name }) else { close(); return }
        model.removeApp(server)
        close()
    }

    private func pickRoots() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        panel.message = "Choose the folders this app works in"; panel.prompt = "Choose"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !draft.roots.contains(url.path) { draft.roots.append(url.path) }
    }
}

/// What a check found: the tools and whether each asks first, prompts, documents, or why it failed.
private struct CheckSummary: View {
    let result: MCPCheckResult
    let signingIn: Bool
    let signIn: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let failure = result.failure {
                HStack(alignment: .top) {
                    Text(failure.needsSignIn ? "This app needs you to sign in." : "Could not connect: \(failure.message)")
                        .font(.callout).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if failure.needsSignIn { Button(signingIn ? "Waiting for the browser…" : "Sign in", action: signIn).disabled(signingIn) }
                }
            } else {
                Text(headline).font(.callout)
                ForEach(result.tools.prefix(12), id: \.name) { tool in
                    Text("\(shortName(tool.name)) — \(tool.asks ? "asks first" : "runs without asking")")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if result.tools.count > 12 { Text("and \(result.tools.count - 12) more").font(.caption).foregroundStyle(.secondary) }
                if !result.prompts.isEmpty {
                    Text("Prompts: " + result.prompts.prefix(8).map { "/\(MCPNaming.normalize(result.name)):\($0.name)" }.joined(separator: "  "))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(result.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(Theme.warn) }
            ForEach(result.serverLog.suffix(3), id: \.self) { Text($0).font(.caption2).foregroundStyle(Theme.tertiary).lineLimit(2) }
        }
        .padding(.top, 4)
    }

    private var headline: String {
        var parts = ["Connected", "\(result.tools.count) tool\(result.tools.count == 1 ? "" : "s")"]
        if let documents = result.resourceCount { parts.append("\(documents) document\(documents == 1 ? "" : "s")") }
        if let version = result.protocolVersion { parts.append("MCP \(version)") }
        return parts.joined(separator: " · ")
    }

    private func shortName(_ qualified: String) -> String {
        let prefix = "mcp__\(MCPNaming.normalize(result.name))__"
        return qualified.hasPrefix(prefix) ? String(qualified.dropFirst(prefix.count)) : qualified
    }
}

// MARK: - Catalog

/// Well-known apps, by category: one click adds those that only need a sign-in or none; those that need the user's
/// own OAuth app open the editor with the steps.
private struct AppCatalogView: View {
    @ObservedObject var model: AppModel
    let customize: (AppDraft) -> Void
    let close: () -> Void
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Pick an app, or connect any other MCP server.").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Other app…") { customize(AppDraft()) }
                    Button("Done", action: close).buttonStyle(PlainLinkButtonStyle())
                }
                if let problem { Text(problem).font(.callout).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true) }
            }
            ForEach(MCPCatalogEntry.Category.allCases, id: \.self) { category in
                Section(category.title) {
                    ForEach(MCPCatalog.entries(in: category)) { entry in
                        CatalogRow(model: model, entry: entry, add: { add(entry) })
                    }
                }
            }
            Section {
                note("These addresses were checked on 1 December 2026. Apps marked \u{201C}Your own OAuth app\u{201D} do not register Offload themselves, so you create one in their developer settings first.")
            }
        }
    }

    private func add(_ entry: MCPCatalogEntry) {
        problem = nil
        if case .ownClient = entry.access { customize(AppDraft(entry)); return }
        if let error = model.saveApp(entry.config(), replacing: nil) { problem = error }
    }
}

private struct CatalogRow: View {
    @ObservedObject var model: AppModel
    let entry: MCPCatalogEntry
    let add: () -> Void
    @State private var signInError: String?

    private var added: MCPServerConfig? { model.config.mcpServers.first(where: entry.matches) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.name)
                    Tag(accessLabel)
                }
                Text(signInError ?? entry.summary).font(.caption).foregroundStyle(signInError == nil ? Color.secondary : Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let server = added {
                let check = model.appChecks[server.name]
                if model.appBusy.contains(server.name) { ProgressView().controlSize(.small) }
                else if check?.failure?.needsSignIn == true, !model.appSignedIn.contains(server.name) {
                    Button("Sign in") { signInError = nil; Task { signInError = await model.signInApp(server) } }
                } else {
                    Text(check.map { $0.ok ? "Added · \($0.tools.count) tools" : "Added" } ?? "Added").font(.caption).foregroundStyle(Theme.tertiary)
                }
            } else {
                Button("Add", action: add)
            }
        }
    }

    private var accessLabel: String {
        switch entry.access {
        case .signIn: return "Sign in"
        case .ownClient: return "Your own OAuth app"
        case .open: return "No sign-in"
        }
    }
}
