import AppKit
import Foundation
import OffloadCore

/// Settings › Apps: connecting MCP servers, checking them, and signing in to remote ones.
extension AppModel {
    /// Keychain account for a token typed in Settings for `name` (sent as `Authorization: Bearer …`).
    nonisolated static func appTokenAccount(_ name: String) -> String { "mcp-token:\(MCPNaming.normalize(name))" }
    /// Keychain account for an OAuth client secret typed in Settings for `name`.
    nonisolated static func appClientSecretAccount(_ name: String) -> String { "mcp-client-secret:\(MCPNaming.normalize(name))" }

    /// Connects to `server`, reads what it offers, and shows the result in its row.
    func checkApp(_ server: MCPServerConfig) {
        guard !appBusy.contains(server.name) else { return }
        appBusy.insert(server.name)
        Task {
            let result = await MCPClientManager.check(server)
            appChecks[server.name] = result
            appBusy.remove(server.name)
            await refreshAppSignIns()
        }
    }

    func checkAllApps() { config.mcpServers.filter(\.enabled).forEach(checkApp) }

    func refreshAppSignIns() async {
        var signedIn = Set<String>()
        for server in config.mcpServers where server.isRemote {
            if await MCPAuth.isSignedIn(server) { signedIn.insert(server.name) }
        }
        appSignedIn = signedIn
    }

    /// Signs in through the browser, then checks the app again. Returns the error to show, or nil.
    @discardableResult
    func signInApp(_ server: MCPServerConfig) async -> String? {
        appBusy.insert(server.name)
        defer { appBusy.remove(server.name) }
        do {
            try await MCPAuth.signIn(server, openURL: { url in DispatchQueue.main.async { NSWorkspace.shared.open(url) } })
        } catch {
            AppLog.shared.warning("sign-in to \(server.name) failed: \(error)")
            return "\(error)"
        }
        await refreshAppSignIns()
        appBusy.remove(server.name)
        if config.mcpServers.contains(where: { $0.name == server.name }) {
            // A signed-in app must reconnect with its token.
            retireAssistantApps()
            checkApp(server)
        }
        return nil
    }

    func signOutApp(_ server: MCPServerConfig) async {
        await MCPAuth.signOut(server)
        appChecks[server.name] = nil
        retireAssistantApps()
        await refreshAppSignIns()
    }

    /// Saves `server`, replacing the app called `original` (nil adds it). Returns the error to show, or nil.
    func saveApp(_ server: MCPServerConfig, replacing original: String?) -> String? {
        if let problem = server.problem { return "This app can't be saved: \(problem)." }
        let key = MCPNaming.normalize(server.name)
        if config.mcpServers.contains(where: { MCPNaming.normalize($0.name) == key && $0.name != original }) {
            return "Another app is already called \u{201C}\(server.name)\u{201D}."
        }
        update { c in
            if let original, let i = c.mcpServers.firstIndex(where: { $0.name == original }) { c.mcpServers[i] = server }
            else { c.mcpServers.append(server) }
        }
        if let original { appChecks[original] = nil }
        appChecks[server.name] = nil
        if server.enabled { checkApp(server) }
        return nil
    }

    func removeApp(_ server: MCPServerConfig) {
        update { $0.mcpServers.removeAll { $0.name == server.name } }
        appChecks[server.name] = nil
        Task {
            await MCPAuth.forget(server)
            // Secrets typed in Settings belong to the app alone.
            for account in [Self.appTokenAccount(server.name), Self.appClientSecretAccount(server.name)] where MCPSecrets.accounts(in: server).contains(account) {
                Keychain.delete(account: account)
            }
            await refreshAppSignIns()
        }
    }

    func setAppEnabled(_ name: String, _ on: Bool) {
        update { c in if let i = c.mcpServers.firstIndex(where: { $0.name == name }) { c.mcpServers[i].enabled = on } }
        if !on { appChecks[name] = nil }
        else if let server = config.mcpServers.first(where: { $0.name == name }) { checkApp(server) }
    }

    /// Drops the assistant's open connections so the next request connects again (after a sign-in or sign-out).
    private func retireAssistantApps() {
        guard let rt = runtime else { return }
        Task { await rt.shutdownAssistantTools() }
    }
}
