import XCTest
@testable import OffloadCore

/// Signs in to a real remote MCP server in the browser and uses it, e.g.
/// `OFFLOAD_LIVE_REMOTE_MCP=https://mcp.linear.app/mcp swift test --filter LiveRemoteMCPTests`. Needs a person to sign
/// in within five minutes. Tokens are kept in memory only (nothing reaches the Keychain); a registration named
/// "Offload" stays on the server. Only read-only tools are called, and only tool names and output lengths are printed.
/// `OFFLOAD_LIVE_REMOTE_TOOL` (and `OFFLOAD_LIVE_REMOTE_ARGS`, a JSON object) choose the tool; by default the first
/// read-only `list_…` tool that needs no arguments. For servers that do not register clients (GitHub), give your own
/// OAuth app in `OFFLOAD_LIVE_REMOTE_CLIENT_ID` and `OFFLOAD_LIVE_REMOTE_CLIENT_SECRET`; `OFFLOAD_LIVE_REMOTE_SCOPES`
/// (space-separated) narrows what is asked for.
final class LiveRemoteMCPTests: XCTestCase {
    var url: String!

    override func setUpWithError() throws {
        let value = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_REMOTE_MCP"] ?? ""
        try XCTSkipIf(value.isEmpty, "set OFFLOAD_LIVE_REMOTE_MCP=<https address of an MCP server> to run")
        url = value
    }

    func log(_ line: String) { FileHandle.standardError.write(Data("[live-remote] \(line)\n".utf8)) }

    func testSigningInToARealServerAndUsingItsTools() async throws {
        let env = ProcessInfo.processInfo.environment
        let secrets = MemorySecretStore()
        let http = URLSessionMCPHTTPClient()
        var config = MCPServerConfig.remote(name: "live", url: url)
        let scopes = (env["OFFLOAD_LIVE_REMOTE_SCOPES"] ?? "").split(separator: " ").map(String.init)
        if let clientID = env["OFFLOAD_LIVE_REMOTE_CLIENT_ID"], !clientID.isEmpty {
            var secretRef: String?
            if let secret = env["OFFLOAD_LIVE_REMOTE_CLIENT_SECRET"], !secret.isEmpty {
                try secrets.set(secret, account: "live-client-secret")
                secretRef = "keychain:live-client-secret"
            }
            config.oauth = MCPOAuthSettings(clientID: clientID, clientSecret: secretRef, scopes: scopes)
        } else if !scopes.isEmpty {
            config.oauth = MCPOAuthSettings(clientID: "", scopes: scopes)
        }
        func manager() -> MCPClientManager { MCPClientManager(configs: [config], transportFactory: { try MCPTransports.make($0, http: http, secrets: secrets) }) }

        // 1. Unauthenticated: the server's 401 is reported as needing sign-in.
        let before = await manager().connectAll(timeout: 30)
        let failure = try XCTUnwrap(before.failed.first, "the server answered without a sign-in; nothing to test")
        XCTAssertEqual(failure.phase, .authorization, failure.message)
        log("before sign-in: \(failure.message)")

        // 2. Sign in through the browser: discovery, registration, PKCE, the loopback redirect, the token exchange.
        let client = try MCPOAuthClient(config: config, http: http, secrets: secrets)
        let server = try await client.discover()
        log("sign-in server: \(server.issuer ?? "(no issuer)"), registration: \(server.registration != nil), checks iss: \(server.checksIssuer)")
        let authorizeURL = Box<URL?>(nil)
        try await client.signIn(openURL: { url in
            authorizeURL.mutate { $0 = url }
            FileHandle.standardError.write(Data("[live-remote] opening the sign-in page; if it does not open, visit:\n\(url.absoluteString)\n".utf8))
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = [url.absoluteString]
            try? open.run()
        }, timeout: 300)
        let q = Dictionary(URLComponents(url: try XCTUnwrap(authorizeURL.value), resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        log("signed in; asked for scope \(q["scope"] ?? "(none)"), resource \(q["resource"] ?? "?")")
        let store = MCPTokenStore(secrets: secrets)
        let key = client.resource
        let first = try XCTUnwrap(store.load(key))
        log("token received: expires \(first.expiresAt.map { "in \(Int($0.timeIntervalSinceNow)) s" } ?? "(no expiry given)"), refresh token: \(first.refreshToken != nil), granted scope: \(first.scope ?? "?")")

        // 3. Signed in: connect, list tools, call a read-only one.
        let m = manager()
        let report = await m.connectAll(timeout: 30)
        XCTAssertEqual(report.working, ["live"], "\(report.failed)")
        let check = await MCPClientManager.check(config, timeout: 30, factory: { try MCPTransports.make($0, http: http, secrets: secrets) })
        log("protocol \(check.protocolVersion ?? "?"); \(report.tools.count) tools; prompts \(check.prompts.count); documents \(check.resourceCount.map(String.init) ?? "none")")
        for spec in report.tools.sorted(by: { $0.name < $1.name }) {
            log("  \(spec.name.replacingOccurrences(of: "mcp__live__", with: "")) [\(spec.tier.rawValue)\(spec.approval == .always ? ", asks" : "")]")
        }
        let readOnly = report.tools.filter { $0.tier == .readOnly && ($0.inputSchema["required"]?.asArray ?? []).isEmpty }
        let chosen = env["OFFLOAD_LIVE_REMOTE_TOOL"].map { "mcp__live__\($0)" }
            ?? (readOnly.first { $0.name.hasSuffix("__list_teams") } ?? readOnly.first { $0.name.contains("__list_") } ?? readOnly.first)?.name
        let tool = try XCTUnwrap(chosen, "no read-only tool without required arguments; set OFFLOAD_LIVE_REMOTE_TOOL")
        let arguments = env["OFFLOAD_LIVE_REMOTE_ARGS"].flatMap { JSONValue(jsonText: $0)?.asObject } ?? [:]
        let d = ToolDispatcher(registry: ToolRegistry(await m.tools()), policy: .readOnly)
        let result = await d.dispatch(ToolCall(name: tool, arguments: arguments))
        XCTAssertEqual(result.outcome, .ran, "\(tool): \(result.output.text.prefix(300))")
        XCTAssertFalse(result.output.isError, "\(tool) failed: \(result.output.text.prefix(300))")
        XCTAssertFalse(result.output.text.isEmpty)
        log("called \(tool): \(result.output.text.count) characters back, error: \(result.output.isError)")

        // 4. An expired token is renewed before use.
        guard first.refreshToken != nil else { log("no refresh token was issued; skipping the renewal checks"); await m.shutdown(); return }
        var expired = try XCTUnwrap(store.load(key))
        expired.expiresAt = Date().addingTimeInterval(-60)
        store.save(key, expired)
        let afterExpiry = await d.dispatch(ToolCall(name: tool, arguments: arguments))
        XCTAssertEqual(afterExpiry.outcome, .ran, String(afterExpiry.output.text.prefix(300)))
        XCTAssertFalse(afterExpiry.output.isError, String(afterExpiry.output.text.prefix(300)))
        let renewed = try XCTUnwrap(store.load(key))
        XCTAssertNotEqual(renewed.accessToken, first.accessToken, "a new access token")
        XCTAssertNotNil(renewed.refreshToken)
        log("renewed before expiry: new access token, refresh token \(renewed.refreshToken == first.refreshToken ? "kept" : "rotated")")

        // 5. A token the server refuses (401) is renewed once and the request sent again.
        var broken = renewed
        broken.accessToken = "not-a-valid-token"
        broken.expiresAt = Date().addingTimeInterval(3_600)
        store.save(key, broken)
        let afterRefusal = await d.dispatch(ToolCall(name: tool, arguments: arguments))
        XCTAssertEqual(afterRefusal.outcome, .ran, String(afterRefusal.output.text.prefix(300)))
        XCTAssertFalse(afterRefusal.output.isError, String(afterRefusal.output.text.prefix(300)))
        XCTAssertNotEqual(store.load(key)?.accessToken, "not-a-valid-token")
        log("a refused token was renewed and the call went through")
        await m.shutdown()
    }
}
