import CryptoKit
import Network
import XCTest
@testable import OffloadCore

/// Plays HTTP servers in-process: each request is recorded and answered by `route`.
final class FakeHTTP: MCPHTTPClient, @unchecked Sendable {
    let requests = Box<[URLRequest]>([])
    var route: @Sendable (URLRequest) async throws -> MCPHTTPResponse
    init(route: @escaping @Sendable (URLRequest) async throws -> MCPHTTPResponse) { self.route = route }
    func open(_ request: URLRequest) async throws -> MCPHTTPResponse {
        requests.mutate { $0.append(request) }
        return try await route(request)
    }
    /// Requests to `path` with `method`, in order.
    func sent(_ method: String, _ path: String) -> [URLRequest] {
        requests.value.filter { $0.httpMethod == method && $0.url?.path == path }
    }
    /// The JSON-RPC methods POSTed, in order.
    var rpcMethods: [String] {
        requests.value.compactMap { r in r.httpBody.flatMap { JSONValue(jsonText: String(decoding: $0, as: UTF8.self))?["method"]?.asString } }
    }
}

extension URLRequest {
    var rpc: JSONValue? { httpBody.flatMap { JSONValue(jsonText: String(decoding: $0, as: UTF8.self)) } }
    var form: [String: String] {
        Dictionary(String(decoding: httpBody ?? Data(), as: UTF8.self).split(separator: "&").map { kv -> (String, String) in
            let p = kv.split(separator: "=", maxSplits: 1).map(String.init)
            return (p[0], (p.count > 1 ? p[1] : "").removingPercentEncoding ?? "")
        }, uniquingKeysWith: { a, _ in a })
    }
}

func json(_ status: Int, _ value: JSONValue, headers: [String: String] = [:]) -> MCPHTTPResponse {
    MCPHTTPResponse(status: status, headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a }, data: Data(value.jsonText.utf8))
}

func events(_ messages: [String]) -> MCPHTTPResponse {
    let body = messages.map { "event: message\ndata: \($0)\n\n" }.joined()
    return MCPHTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream"], data: Data(body.utf8))
}

final class MCPRemoteTests: XCTestCase {
    var memory: MemoryService!

    override func setUp() async throws {
        let store = try T.store()
        let indexer = Indexer(store: store, embedder: HashingEmbedder())
        try await T.indexNote("Home/Apartment.md", "# Apartment\nLandlord is Mr. Alvarez.\n", into: indexer)
        memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()))
    }

    /// A Streamable HTTP server at /mcp in front of Offload's own MCP server: a session ID from `initialize`, which
    /// every later POST must carry; answers as JSON or, with `streamed`, as events after a log notification.
    func streamable(_ server: MCPServer, streamed: Bool = false, sessions: Box<Int> = Box(0), expire: Box<Bool> = Box(false)) -> @Sendable (URLRequest) async throws -> MCPHTTPResponse {
        { request in
            switch request.httpMethod {
            case "GET": return MCPHTTPResponse(status: 405)
            case "DELETE": return MCPHTTPResponse(status: 200)
            default: break
            }
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let method = JSONValue(jsonText: body)?["method"]?.asString
            var headers: [String: String] = [:]
            if method == "initialize" {
                sessions.mutate { $0 += 1 }
                headers["Mcp-Session-Id"] = "sess-\(sessions.value)"
            } else {
                if request.value(forHTTPHeaderField: "Mcp-Session-Id") != "sess-\(sessions.value)" { return MCPHTTPResponse(status: 400) }
                if method == "tools/call", expire.value { expire.mutate { $0 = false }; return MCPHTTPResponse(status: 404) }
            }
            guard let reply = await server.handle(body) else { return MCPHTTPResponse(status: 202) }
            if streamed {
                let log: JSONValue = ["jsonrpc": "2.0", "method": "notifications/message", "params": ["level": "info", "data": "working on it"]]
                var r = events([log.jsonText, reply])
                r.headers.merge(headers.mapKeys { $0.lowercased() }) { a, _ in a }
                return r
            }
            return MCPHTTPResponse(status: 200, headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a }, data: Data(reply.utf8))
        }
    }

    func manager(_ configs: [MCPServerConfig], http: MCPHTTPClient, secrets: SecretStore = MemorySecretStore()) -> MCPClientManager {
        MCPClientManager(configs: configs, transportFactory: { try MCPTransports.make($0, http: http, secrets: secrets) })
    }

    // MARK: Server-sent events

    func testEventStreamsParseAcrossChunksAndLineEnds() throws {
        var parser = SSEParser()
        var out: [SSEEvent] = []
        // A BOM, a comment, CRLF split across chunks, a lone CR, multi-line data, id and retry.
        for chunk in ["\u{FEFF}: keep-alive\r", "\ndata: one\r\n", "\r\nevent: endpoint\rdata: /messages?s=1\r\r", "id: 7\nretry: 2500\ndata: a\ndata: b\n", "\n", "data: unfinished"] {
            out += try parser.feed(Data(chunk.utf8))
        }
        XCTAssertEqual(out, [
            SSEEvent(event: "message", data: "one", id: nil),
            SSEEvent(event: "endpoint", data: "/messages?s=1", id: nil),
            SSEEvent(event: "message", data: "a\nb", id: "7"),
        ])
        XCTAssertEqual(parser.retry, 2500)
        XCTAssertEqual(parser.lastEventID, "7")
        var empty = SSEParser()
        XCTAssertEqual(try empty.feed(Data("event: x\n\ndata:\n\n".utf8)), [], "an event without data is not dispatched")
    }

    // MARK: Streamable HTTP

    func testStreamableHTTPKeepsTheSessionAndSendsTheNegotiatedVersion() async throws {
        let http = FakeHTTP(route: streamable(MCPServer(memory: memory)))
        let m = manager([.remote(name: "kb", url: "https://mcp.example.com/mcp")], http: http)
        let report = await m.connectAll()
        XCTAssertEqual(report.working, ["kb"], "\(report.failed)")
        XCTAssertEqual(Set(report.tools.map(\.name)), ["mcp__kb__get_profile", "mcp__kb__search_memory", "mcp__kb__read_item"])

        let d = ToolDispatcher(registry: ToolRegistry(await m.tools()), policy: PermissionPolicy(mode: .act))
        let found = await d.dispatch(ToolCall(name: "mcp__kb__search_memory", arguments: ["query": "landlord"]))
        XCTAssertEqual(found.outcome, .ran, found.output.text)
        XCTAssertTrue(found.output.text.contains("Mr. Alvarez"))

        let posts = http.sent("POST", "/mcp")
        XCTAssertEqual(posts.compactMap { $0.rpc?["method"]?.asString }, ["initialize", "notifications/initialized", "tools/list", "tools/call"],
                       "nothing is sent before the handshake has finished")
        XCTAssertNil(posts[0].value(forHTTPHeaderField: "Mcp-Session-Id"))
        XCTAssertNil(posts[0].value(forHTTPHeaderField: "MCP-Protocol-Version"), "the version is negotiated by initialize itself")
        XCTAssertEqual(posts[0].value(forHTTPHeaderField: "Accept"), "application/json, text/event-stream")
        for later in posts.dropFirst() {
            XCTAssertEqual(later.value(forHTTPHeaderField: "Mcp-Session-Id"), "sess-1")
            XCTAssertEqual(later.value(forHTTPHeaderField: "MCP-Protocol-Version"), MCPConnection.protocolVersion)
        }

        await m.shutdown()
        try await waitUntil { !http.sent("DELETE", "/mcp").isEmpty }
        XCTAssertEqual(http.sent("DELETE", "/mcp").first?.value(forHTTPHeaderField: "Mcp-Session-Id"), "sess-1", "closing ends the session on the server")
    }

    func testAnswersSentAsAnEventStreamArriveWithTheServersOtherMessages() async throws {
        let http = FakeHTTP(route: streamable(MCPServer(memory: memory), streamed: true))
        let result = await MCPClientManager.check(.remote(name: "kb", url: "https://mcp.example.com/mcp"), timeout: 5, factory: { try MCPTransports.make($0, http: http, secrets: MemorySecretStore()) })
        XCTAssertTrue(result.ok, "\(String(describing: result.failure))")
        XCTAssertEqual(result.tools.count, 3)
        XCTAssertEqual(result.protocolVersion, MCPConnection.protocolVersion)
        XCTAssertTrue(result.serverLog.contains("[info] working on it"), "\(result.serverLog)")
    }

    func testAnExpiredSessionIsReplacedAndTheCallRunsOnce() async throws {
        let sessions = Box(0), expire = Box(false)
        let http = FakeHTTP(route: streamable(MCPServer(memory: memory), sessions: sessions, expire: expire))
        let m = manager([.remote(name: "kb", url: "https://mcp.example.com/mcp")], http: http)
        _ = await m.connectAll()
        expire.mutate { $0 = true }
        let d = ToolDispatcher(registry: ToolRegistry(await m.tools()), policy: PermissionPolicy(mode: .act))
        let r = await d.dispatch(ToolCall(name: "mcp__kb__search_memory", arguments: ["query": "landlord"]))
        XCTAssertEqual(r.outcome, .ran, r.output.text)
        XCTAssertTrue(r.output.text.contains("Mr. Alvarez"))
        XCTAssertEqual(sessions.value, 2, "a second session was started")
        XCTAssertEqual(http.rpcMethods.filter { $0 == "tools/call" }.count, 2, "refused once (404), then run in the new session")
        await m.shutdown()
    }

    func testAnHTTPErrorIsReportedWithItsStatus() async {
        let http = FakeHTTP { _ in MCPHTTPResponse(status: 502, data: Data("Bad gateway\nupstream down".utf8)) }
        let report = await manager([MCPServerConfig.remote(name: "down", url: "https://mcp.example.com/mcp")], http: http).connectAll(timeout: 5)
        let failure = try? XCTUnwrap(report.failed.first)
        XCTAssertEqual(failure?.phase, .initialize)
        XCTAssertTrue(failure?.message.contains("502") == true, failure?.message ?? "")
        XCTAssertTrue(failure?.recoverable == true)
    }

    // MARK: No HTTP+SSE

    func testAServerThatRefusesThePOSTIsReportedWithoutTryingTheOldSSETransport() async throws {
        let http = FakeHTTP { r in r.httpMethod == "GET" ? MCPHTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream"]) : MCPHTTPResponse(status: 405) }
        let report = await manager([.remote(name: "old", url: "https://mcp.example.com/sse")], http: http).connectAll(timeout: 5)
        let failure = try XCTUnwrap(report.failed.first)
        XCTAssertTrue(failure.message.contains("405"), failure.message)
        XCTAssertEqual(http.requests.value.map { $0.httpMethod ?? "" }, ["POST"], "no GET stream is opened looking for an SSE endpoint")
    }

    // MARK: Addresses and headers

    func testOnlyHTTPSAddressesExceptOnThisMac() {
        XCTAssertNotNil(MCPServerConfig.remote(name: "a", url: "http://example.com/mcp").problem)
        XCTAssertNotNil(MCPServerConfig.remote(name: "a", url: "ftp://example.com/mcp").problem)
        XCTAssertNotNil(MCPServerConfig.remote(name: "a", url: "").problem)
        XCTAssertNil(MCPServerConfig.remote(name: "a", url: "https://example.com/mcp").problem)
        XCTAssertNil(MCPServerConfig.remote(name: "a", url: "http://127.0.0.1:3000/mcp").problem)
        XCTAssertNil(MCPServerConfig.remote(name: "a", url: "http://localhost:3000/mcp").problem)
        XCTAssertThrowsError(try MCPTransports.make(.remote(name: "a", url: "http://example.com/mcp"), http: FakeHTTP { _ in MCPHTTPResponse(status: 200) }, secrets: MemorySecretStore()))
    }

    func testHeadersReadKeychainValuesAndAnAuthorizationHeaderReplacesSignIn() async throws {
        let secrets = MemorySecretStore()
        try secrets.set("tok-123", account: "my-token")
        let http = FakeHTTP(route: streamable(MCPServer(memory: memory)))
        let config = MCPServerConfig.remote(name: "kb", url: "https://mcp.example.com/mcp", headers: ["Authorization": "Bearer keychain:my-token", "X-Team": "blue"])
        let report = await manager([config], http: http, secrets: secrets).connectAll()
        XCTAssertEqual(report.working, ["kb"])
        let first = try XCTUnwrap(http.requests.value.first)
        XCTAssertEqual(first.value(forHTTPHeaderField: "Authorization"), "Bearer tok-123")
        XCTAssertEqual(first.value(forHTTPHeaderField: "X-Team"), "blue")
        XCTAssertNil(secrets.get(MCPTokenStore.account), "no OAuth sign-in is used or stored")

        let missing = MCPServerConfig.remote(name: "kb", url: "https://mcp.example.com/mcp", headers: ["Authorization": "Bearer keychain:nope"])
        XCTAssertThrowsError(try MCPTransports.make(missing, http: http, secrets: secrets)) { XCTAssertTrue("\($0)".contains("nope")) }
        XCTAssertEqual(MCPSecrets.accounts(in: config), ["my-token"])
    }

    func testOldConfigsStillLoadAndRemoteOnesRoundTrip() throws {
        let old = try JSONDecoder().decode(MCPServerConfig.self, from: Data(#"{"name":"notes","command":"npx","args":["x"]}"#.utf8))
        XCTAssertEqual(old.transport, .stdio)
        XCTAssertTrue(old.allowElicitation)
        XCTAssertFalse(old.allowSampling)
        let guessed = try JSONDecoder().decode(MCPServerConfig.self, from: Data(#"{"name":"r","url":"https://a.example/mcp"}"#.utf8))
        XCTAssertEqual(guessed.transport, .http, "an entry with only a URL is a remote one")
        let oldSSE = try JSONDecoder().decode(MCPServerConfig.self, from: Data(#"{"name":"w","transport":"sse","url":"https://a.example/sse"}"#.utf8))
        XCTAssertEqual(oldSSE.transport, .http, "an entry saved for the removed SSE transport still loads, as Streamable HTTP")
        var remote = MCPServerConfig.remote(name: "gh", url: "https://api.example.com/mcp", headers: ["X": "1"])
        remote.oauth = MCPOAuthSettings(clientID: "cid", clientSecret: "keychain:s", scopes: ["repo"])
        remote.roots = ["/tmp/work"]; remote.allowSampling = true
        let again = try JSONDecoder().decode(MCPServerConfig.self, from: JSONEncoder().encode(remote))
        XCTAssertEqual(again, remote)
        XCTAssertNotEqual(MCPServerConfig.remote(name: "a", url: "https://x.example/mcp").signature, MCPServerConfig.remote(name: "b", url: "https://y.example/mcp").signature)
        XCTAssertEqual(MCPServerConfig.remote(name: "a", url: "https://X.example/mcp").signature, MCPServerConfig.remote(name: "b", url: "https://x.example/mcp").signature,
                       "the same address is the same server")
    }

    // MARK: OAuth

    /// A protected server at https://mcp.example.com/mcp with its sign-in server at https://auth.example.com/tenant.
    final class OAuthWorld: @unchecked Sendable {
        let valid = Box<Set<String>>([])
        let minted = Box(0)
        let refreshTokens = Box<Set<String>>([])
        let challenge = Box<String?>(nil)
        let registrations = Box<[JSONValue]>([])
        var advertisesRegistration = true
        var authMethods: [String]? = nil
        // Weak: a closing transport may still end its session after the test is over.
        lazy var http: FakeHTTP = FakeHTTP { [weak self] request in
            guard let self else { return MCPHTTPResponse(status: 410) }
            return try await self.handle(request)
        }
        let mcp: @Sendable (URLRequest) async throws -> MCPHTTPResponse

        init(mcp: @escaping @Sendable (URLRequest) async throws -> MCPHTTPResponse) { self.mcp = mcp }

        func mint() -> (String, String) {
            minted.mutate { $0 += 1 }
            let n = minted.value
            valid.mutate { $0.insert("AT-\(n)") }
            refreshTokens.mutate { $0.insert("RT-\(n)") }
            return ("AT-\(n)", "RT-\(n)")
        }

        func handle(_ r: URLRequest) async throws -> MCPHTTPResponse {
            let url = r.url!
            switch (url.host!, url.path) {
            case ("mcp.example.com", "/mcp"):
                let auth = r.value(forHTTPHeaderField: "Authorization") ?? ""
                // Like GitHub: a token that is not even shaped like one gets 400, with an invalid_token challenge.
                if auth.hasPrefix("Bearer "), !auth.dropFirst(7).hasPrefix("AT-") {
                    return MCPHTTPResponse(status: 400, headers: ["WWW-Authenticate": #"Bearer error="invalid_token", error_description="Invalid token", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp""#])
                }
                guard auth.hasPrefix("Bearer "), valid.value.contains(String(auth.dropFirst(7))) else {
                    return MCPHTTPResponse(status: 401, headers: ["WWW-Authenticate": #"Bearer error="invalid_token", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp", scope="files:read""#])
                }
                return try await mcp(r)
            case ("mcp.example.com", "/.well-known/oauth-protected-resource/mcp"):
                return json(200, ["resource": "https://mcp.example.com/mcp", "authorization_servers": ["https://auth.example.com/tenant"], "scopes_supported": ["files:read", "files:write"]])
            case ("auth.example.com", "/.well-known/oauth-authorization-server/tenant"):
                var meta: JSONObject = [
                    "issuer": "https://auth.example.com/tenant", "authorization_endpoint": "https://auth.example.com/tenant/authorize",
                    "token_endpoint": "https://auth.example.com/tenant/token", "code_challenge_methods_supported": ["S256"],
                ]
                if advertisesRegistration { meta["registration_endpoint"] = "https://auth.example.com/tenant/register" }
                if let authMethods { meta["token_endpoint_auth_methods_supported"] = .array(authMethods.map { .string($0) }) }
                return json(200, .object(meta))
            case ("auth.example.com", "/tenant/register"):
                let body = r.rpc ?? .null
                registrations.mutate { $0.append(body) }
                return json(201, ["client_id": "client-123", "token_endpoint_auth_method": "none"])
            case ("auth.example.com", "/tenant/token"):
                let form = r.form
                switch form["grant_type"] {
                case "authorization_code":
                    guard form["code"] == "CODE-1", form["resource"] == "https://mcp.example.com/mcp" else { return json(400, ["error": "invalid_grant"]) }
                    guard let verifier = form["code_verifier"], OAuthWorld.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) == challenge.value else {
                        return json(400, ["error": "invalid_grant", "error_description": "PKCE failed"])
                    }
                case "refresh_token":
                    guard let token = form["refresh_token"], refreshTokens.value.contains(token) else { return json(400, ["error": "invalid_grant"]) }
                    refreshTokens.mutate { $0.remove(token) }       // rotated
                default: return json(400, ["error": "unsupported_grant_type"])
                }
                let (access, refresh) = mint()
                return json(200, ["access_token": .string(access), "refresh_token": .string(refresh), "expires_in": 3600, "token_type": "Bearer"])
            default:
                return MCPHTTPResponse(status: 404)
            }
        }

        static func base64URL(_ d: Data) -> String { GoogleAuth.base64URL(d) }

        /// Acts as the browser: records the authorization request and follows the redirect with a code.
        func browser(_ seen: Box<[String: String]>) -> @Sendable (URL) -> Void {
            { [challenge] url in
                let q = Dictionary(URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
                seen.mutate { $0 = q }
                challenge.mutate { $0 = q["code_challenge"] }
                Task { _ = try? await URLSession.shared.data(from: URL(string: "\(q["redirect_uri"]!)?code=CODE-1&state=\(q["state"]!)&iss=https://auth.example.com/tenant")!) }
            }
        }
    }

    func testSigningInFindsTheServerRegistersAndKeepsTokensFresh() async throws {
        let world = OAuthWorld(mcp: streamable(MCPServer(memory: memory)))
        let secrets = MemorySecretStore()
        let config = MCPServerConfig.remote(name: "files", url: "https://mcp.example.com/mcp")

        // Before signing in: the server's 401 becomes "needs sign-in", which retrying will not fix.
        let before = await manager([config], http: world.http, secrets: secrets).connectAll(timeout: 5)
        let failure = try XCTUnwrap(before.failed.first)
        XCTAssertEqual(failure.phase, .authorization)
        XCTAssertTrue(failure.needsSignIn)
        XCTAssertFalse(failure.recoverable)

        let seen = Box<[String: String]>([:])
        let client = try MCPOAuthClient(config: config, http: world.http, secrets: secrets)
        try await client.signIn(openURL: world.browser(seen), timeout: 20)
        let isSignedIn = await client.isSignedIn
        XCTAssertTrue(isSignedIn)

        let q = seen.value
        XCTAssertEqual(q["response_type"], "code")
        XCTAssertEqual(q["client_id"], "client-123", "the client registered itself")
        XCTAssertEqual(q["code_challenge_method"], "S256")
        XCTAssertEqual(q["resource"], "https://mcp.example.com/mcp", "tokens are bound to this server (RFC 8707)")
        XCTAssertEqual(q["scope"], "files:read", "the scope the server's challenge asked for")
        XCTAssertTrue(q["redirect_uri"]!.hasPrefix("http://127.0.0.1:") && q["redirect_uri"]!.hasSuffix("/callback"))
        let registration = try XCTUnwrap(world.registrations.value.first)
        XCTAssertEqual(registration["redirect_uris"]?.asArray?.first?.asString, q["redirect_uri"])
        XCTAssertEqual(registration["token_endpoint_auth_method"]?.asString, "none", "a public client: no secret to leak")

        let stored = try XCTUnwrap(MCPTokenStore(secrets: secrets).load("https://mcp.example.com/mcp"))
        XCTAssertEqual(stored.accessToken, "AT-1")
        XCTAssertEqual(stored.refreshToken, "RT-1")

        // Signed in: requests carry the token.
        let m = manager([config], http: world.http, secrets: secrets)
        let report = await m.connectAll(timeout: 5)
        XCTAssertEqual(report.working, ["files"], "\(report.failed)")
        XCTAssertEqual(world.http.sent("POST", "/mcp").last?.value(forHTTPHeaderField: "Authorization"), "Bearer AT-1")

        // An expired token is renewed before it is sent.
        var expired = stored
        expired.expiresAt = Date().addingTimeInterval(-10)
        MCPTokenStore(secrets: secrets).save("https://mcp.example.com/mcp", expired)
        let d = ToolDispatcher(registry: ToolRegistry(await m.tools()), policy: PermissionPolicy(mode: .act))
        var r = await d.dispatch(ToolCall(name: "mcp__files__search_memory", arguments: ["query": "landlord"]))
        XCTAssertEqual(r.outcome, .ran, r.output.text)
        XCTAssertEqual(world.http.sent("POST", "/mcp").last?.value(forHTTPHeaderField: "Authorization"), "Bearer AT-2")
        XCTAssertEqual(MCPTokenStore(secrets: secrets).load("https://mcp.example.com/mcp")?.refreshToken, "RT-2", "the rotated refresh token is kept")

        // The server revokes a token it had accepted: refreshed once, and the request is sent again.
        world.valid.mutate { $0.remove("AT-2") }
        r = await d.dispatch(ToolCall(name: "mcp__files__search_memory", arguments: ["query": "landlord"]))
        XCTAssertEqual(r.outcome, .ran, r.output.text)
        XCTAssertEqual(world.http.sent("POST", "/mcp").last?.value(forHTTPHeaderField: "Authorization"), "Bearer AT-3")

        // A malformed token answered with 400 and an invalid_token challenge (as GitHub does) is renewed the same way.
        var garbled = try XCTUnwrap(MCPTokenStore(secrets: secrets).load("https://mcp.example.com/mcp"))
        garbled.accessToken = "garbled"
        MCPTokenStore(secrets: secrets).save("https://mcp.example.com/mcp", garbled)
        r = await d.dispatch(ToolCall(name: "mcp__files__search_memory", arguments: ["query": "landlord"]))
        XCTAssertEqual(r.outcome, .ran, r.output.text)
        XCTAssertEqual(world.http.sent("POST", "/mcp").last?.value(forHTTPHeaderField: "Authorization"), "Bearer AT-4")

        // When the refresh token is refused too, the user has to sign in again.
        world.valid.mutate { $0.removeAll() }
        world.refreshTokens.mutate { $0.removeAll() }
        r = await d.dispatch(ToolCall(name: "mcp__files__search_memory", arguments: ["query": "landlord"]))
        XCTAssertTrue(r.output.isError)
        XCTAssertTrue(r.output.text.contains("sign-in"), r.output.text)
        let after = MCPTokenStore(secrets: secrets).load("https://mcp.example.com/mcp")
        XCTAssertNil(after?.refreshToken)
        XCTAssertEqual(after?.clientID, "client-123", "the registration is kept for the next sign-in")
        await m.shutdown()

        await client.signOut()
        let signedOut = await client.isSignedIn
        XCTAssertFalse(signedOut)
        await client.forget()
        XCTAssertNil(secrets.get(MCPTokenStore.account), "forgetting the only app removes the Keychain item")
    }

    func testAConfiguredClientSignsInWithItsSecretAndRegistersNothing() async throws {
        let world = OAuthWorld(mcp: streamable(MCPServer(memory: memory)))
        world.advertisesRegistration = false
        world.authMethods = ["client_secret_basic"]
        let secrets = MemorySecretStore()
        try secrets.set("s3cret", account: "files-secret")
        var config = MCPServerConfig.remote(name: "files", url: "https://mcp.example.com/mcp")

        // Without a client ID, a server that does not register clients cannot be signed in to.
        let client = try MCPOAuthClient(config: config, http: world.http, secrets: secrets)
        do { try await client.signIn(openURL: { _ in }, timeout: 2); XCTFail("signed in without a client") }
        catch { XCTAssertEqual(error as? MCPAuthError, .noClient) }

        config.oauth = MCPOAuthSettings(clientID: "preset-id", clientSecret: "keychain:files-secret", scopes: ["files:read", "files:write"])
        let seen = Box<[String: String]>([:])
        try await MCPOAuthClient(config: config, http: world.http, secrets: secrets).signIn(openURL: world.browser(seen), timeout: 20)
        XCTAssertEqual(seen.value["client_id"], "preset-id")
        XCTAssertEqual(seen.value["redirect_uri"], MCPOAuthClient.ownClientRedirect, "the fixed address the user registered with their app")
        XCTAssertEqual(MCPOAuthClient.ownClientRedirect, "http://127.0.0.1:47823/callback")
        XCTAssertEqual(seen.value["scope"], "files:read files:write", "the user's scopes win")
        XCTAssertTrue(world.registrations.value.isEmpty)
        let token = try XCTUnwrap(world.http.sent("POST", "/tenant/token").first)
        XCTAssertEqual(token.value(forHTTPHeaderField: "Authorization"), "Basic " + Data("preset-id:s3cret".utf8).base64EncodedString())
        XCTAssertNil(token.form["client_secret"], "the secret is not also in the form")
    }

    func testDiscoveryFollowsTheSpecsOrderAndRefusesWhatIsUnsafe() async throws {
        // A 2025-03-26 server: no resource metadata and no server metadata, so the default endpoints at its origin.
        let bare = FakeHTTP { _ in MCPHTTPResponse(status: 404) }
        let old = try MCPOAuthClient(config: .remote(name: "o", url: "https://old.example.com/v1/mcp"), http: bare, secrets: MemorySecretStore())
        let server = try await old.discover()
        XCTAssertEqual(server.authorization.absoluteString, "https://old.example.com/authorize")
        XCTAssertEqual(server.token.absoluteString, "https://old.example.com/token")
        XCTAssertEqual(server.registration?.absoluteString, "https://old.example.com/register")
        XCTAssertEqual(bare.requests.value.map { $0.url!.absoluteString }, [
            "https://old.example.com/v1/mcp",
            "https://old.example.com/.well-known/oauth-protected-resource/v1/mcp", "https://old.example.com/.well-known/oauth-protected-resource",
            "https://old.example.com/.well-known/oauth-authorization-server", "https://old.example.com/.well-known/openid-configuration",
        ], "probe, then the path-specific resource metadata before the origin's")

        // Metadata that points elsewhere, insecure endpoints, or no PKCE: refused.
        func refuses(_ meta: [String: JSONValue], prm: JSONValue = ["resource": "https://mcp.example.com/mcp", "authorization_servers": ["https://auth.example.com"]]) async -> MCPAuthError? {
            let http = FakeHTTP { r in
                switch r.url!.path {
                case "/.well-known/oauth-protected-resource/mcp": return json(200, prm)
                case "/.well-known/oauth-authorization-server": return json(200, .object(meta))
                default: return MCPHTTPResponse(status: 401)
                }
            }
            do { _ = try await MCPOAuthClient(config: .remote(name: "x", url: "https://mcp.example.com/mcp"), http: http, secrets: MemorySecretStore()).discover(); return nil }
            catch { return error as? MCPAuthError }
        }
        let good: [String: JSONValue] = ["authorization_endpoint": "https://auth.example.com/a", "token_endpoint": "https://auth.example.com/t"]
        let accepted = await refuses(good)
        XCTAssertNil(accepted)
        var plainHTTP = good; plainHTTP["token_endpoint"] = "http://auth.example.com/t"
        let insecure = await refuses(plainHTTP)
        XCTAssertNotNil(insecure)
        var noPKCE = good; noPKCE["code_challenge_methods_supported"] = ["plain"]
        let pkce = await refuses(noPKCE)
        XCTAssertNotNil(pkce)
        let elsewhere = await refuses(good, prm: ["resource": "https://other.example.org/mcp", "authorization_servers": ["https://auth.example.com"]])
        XCTAssertNotNil(elsewhere, "resource metadata for another site is not trusted")
    }

    func testChallengesAndAddresses() {
        let c = MCPAuthChallenge(header: #"Bearer realm="mcp", error="insufficient_scope", scope="a b", resource_metadata="https://x.example/.well-known/oauth-protected-resource""#)
        XCTAssertEqual(c?.scope, "a b")
        XCTAssertEqual(c?.error, "insufficient_scope")
        XCTAssertEqual(c?.resourceMetadata?.absoluteString, "https://x.example/.well-known/oauth-protected-resource")
        XCTAssertEqual(MCPAuthChallenge(header: "Bearer error=invalid_token")?.error, "invalid_token")
        XCTAssertNil(MCPAuthChallenge(header: nil))
        XCTAssertTrue(MCPHTTPTransport.refusesToken(status: 401, challenge: nil))
        XCTAssertTrue(MCPHTTPTransport.refusesToken(status: 400, challenge: #"Bearer error="invalid_token""#))
        XCTAssertTrue(MCPHTTPTransport.refusesToken(status: 403, challenge: #"Bearer error="insufficient_scope", scope="repo""#))
        XCTAssertFalse(MCPHTTPTransport.refusesToken(status: 400, challenge: nil), "a plain bad request is not about the token")
        XCTAssertFalse(MCPHTTPTransport.refusesToken(status: 403, challenge: nil))
        XCTAssertEqual(MCPOAuthClient.canonicalResource(URL(string: "HTTPS://MCP.Example.com/Path#frag")!), "https://mcp.example.com/Path")
        XCTAssertEqual(MCPOAuthClient.canonicalResource(URL(string: "https://mcp.example.com/")!), "https://mcp.example.com")
        XCTAssertEqual(MCPOAuthClient.authServerMetadataURLs(URL(string: "https://auth.example.com/tenant1")!).map(\.absoluteString), [
            "https://auth.example.com/.well-known/oauth-authorization-server/tenant1",
            "https://auth.example.com/.well-known/openid-configuration/tenant1",
            "https://auth.example.com/tenant1/.well-known/openid-configuration",
        ])
    }

    func testAResetRemovesAppSignInsAndTheKeysTheirSettingsName() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("offload-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let paths = AppPaths(support: support)
        var cfg = OffloadConfig()
        cfg.mcpServers = [.remote(name: "gh", url: "https://api.example.com/mcp", headers: ["Authorization": "Bearer keychain:mcp-token:gh"]),
                          MCPServerConfig(name: "local", command: "x", env: ["KEY": "keychain:local-key"])]
        try paths.save(cfg)
        var removed: [String] = []
        try Reset.perform(.everything, paths: paths, removeSchedule: {}, removeSecret: { removed.append($0) })
        XCTAssertTrue(removed.contains(MCPTokenStore.account))
        XCTAssertTrue(removed.contains("mcp-token:gh"))
        XCTAssertTrue(removed.contains("local-key"))
    }

    // MARK: A real socket

    func testARealHTTPServerOnThisMacEndToEnd() async throws {
        let server = MCPServer(memory: memory)
        let local = try await LocalHTTPServer.start { request in
            switch request.method {
            case "GET": return .init(status: 405)
            case "DELETE": return .init(status: 200)
            default: break
            }
            let body = String(decoding: request.body, as: UTF8.self)
            let method = JSONValue(jsonText: body)?["method"]?.asString
            guard let reply = await server.handle(body) else { return .init(status: 202) }
            if method == "initialize" { return .init(status: 200, headers: ["Content-Type": "application/json", "Mcp-Session-Id": "real-1"], chunks: [Data(reply.utf8)]) }
            // Everything else streams: a notification, a pause, then the answer, on a connection left open until then.
            let log: JSONValue = ["jsonrpc": "2.0", "method": "notifications/message", "params": ["level": "info", "data": "streaming"]]
            return .init(status: 200, headers: ["Content-Type": "text/event-stream", "Cache-Control": "no-cache"], chunks: [
                Data("event: message\ndata: \(log.jsonText)\n\n".utf8), Data(": keep-alive\n\n".utf8), Data("event: message\ndata: \(reply)\n\n".utf8),
            ], pause: 0.2)
        }
        defer { local.stop() }
        let config = MCPServerConfig.remote(name: "here", url: "http://127.0.0.1:\(local.port)/mcp")
        let m = MCPClientManager(configs: [config], transportFactory: { try MCPTransports.make($0, http: URLSessionMCPHTTPClient(), secrets: MemorySecretStore()) })
        let report = await m.connectAll(timeout: 10)
        XCTAssertEqual(report.working, ["here"], "\(report.failed)")
        let d = ToolDispatcher(registry: ToolRegistry(await m.tools()), policy: PermissionPolicy(mode: .act))
        let r = await d.dispatch(ToolCall(name: "mcp__here__search_memory", arguments: ["query": "landlord"]))
        XCTAssertTrue(r.output.text.contains("Mr. Alvarez"), r.output.text)
        XCTAssertEqual(local.seen.value.filter { $0.method == "POST" }.dropFirst().compactMap { $0.headers["mcp-session-id"] }.first, "real-1")
        await m.shutdown()
    }
}

// MARK: - Helpers

func waitUntil(timeout: TimeInterval = 2, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { XCTFail("timed out waiting"); return }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}

extension Dictionary {
    func mapKeys<K: Hashable>(_ f: (Key) -> K) -> [K: Value] { Dictionary<K, Value>(map { (f($0.key), $0.value) }, uniquingKeysWith: { a, _ in a }) }
}

/// A minimal HTTP/1.1 server on 127.0.0.1 for one test: reads a request (Content-Length body), answers it, and
/// streams the answer's chunks with a pause between them before closing the connection.
final class LocalHTTPServer: @unchecked Sendable {
    struct Request: Sendable { var method: String; var path: String; var headers: [String: String]; var body: Data }
    struct Response: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        var pause: TimeInterval = 0
    }

    private let listener: NWListener
    private(set) var port: UInt16 = 0
    let seen = Box<[Request]>([])
    private let handler: @Sendable (Request) async -> Response

    private init(listener: NWListener, handler: @escaping @Sendable (Request) async -> Response) {
        self.listener = listener; self.handler = handler
    }

    static func start(_ handler: @escaping @Sendable (Request) async -> Response) async throws -> LocalHTTPServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let server = LocalHTTPServer(listener: listener, handler: handler)
        listener.newConnectionHandler = { server.serve($0) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let once = Box(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if !once.value { once.mutate { $0 = true }; server.port = listener.port?.rawValue ?? 0; c.resume() }
                case .failed(let e): if !once.value { once.mutate { $0 = true }; c.resume(throwing: e) }
                default: break
                }
            }
            listener.start(queue: .global())
        }
        return server
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, done, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let parts = head[0].split(separator: " ")
                var headers: [String: String] = [:]
                for line in head.dropFirst() {
                    if let colon = line.firstIndex(of: ":") { headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
                }
                let length = Int(headers["content-length"] ?? "0") ?? 0
                let body = buffer[end.upperBound...]
                if body.count >= length {
                    let request = Request(method: String(parts[0]), path: String(parts.count > 1 ? parts[1] : "/"), headers: headers, body: Data(body.prefix(length)))
                    seen.mutate { $0.append(request) }
                    Task { await self.respond(connection, request) }
                    return
                }
            }
            if done || error != nil { connection.cancel(); return }
            read(connection, buffer)
        }
    }

    private func respond(_ connection: NWConnection, _ request: Request) async {
        let response = await handler(request)
        let reason = [200: "OK", 202: "Accepted", 404: "Not Found", 405: "Method Not Allowed"][response.status] ?? "Status"
        var head = "HTTP/1.1 \(response.status) \(reason)\r\nConnection: close\r\n"
        for (k, v) in response.headers { head += "\(k): \(v)\r\n" }
        if response.chunks.count <= 1 { head += "Content-Length: \(response.chunks.first?.count ?? 0)\r\n" }
        head += "\r\n"
        send(connection, Data(head.utf8))
        for (i, chunk) in response.chunks.enumerated() {
            if i > 0, response.pause > 0 { try? await Task.sleep(nanoseconds: UInt64(response.pause * 1e9)) }
            send(connection, chunk)
        }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func send(_ connection: NWConnection, _ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }
}

// MARK: - Catalog

final class MCPCatalogTests: XCTestCase {
    func testEveryEntryIsUsableAndDistinct() {
        let entries = MCPCatalog.entries
        XCTAssertEqual(entries.count, 25)
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count, "short names are unique")
        XCTAssertEqual(Set(entries.map { MCPNaming.normalize($0.name) }).count, entries.count, "app names stay distinct as tool prefixes")
        XCTAssertEqual(Set(entries.map { $0.config().signature }).count, entries.count, "no address twice")
        for entry in entries {
            XCTAssertNil(entry.config().problem, entry.name)
            XCTAssertTrue(entry.url.hasPrefix("https://"), entry.name)
            XCTAssertEqual(entry.config().transport, .http, "everything in it speaks Streamable HTTP")
            XCTAssertFalse(entry.summary.isEmpty)
            if case .ownClient(let console) = entry.access { XCTAssertTrue(console.hasPrefix("https://"), entry.name) }
        }
        for category in MCPCatalogEntry.Category.allCases { XCTAssertFalse(MCPCatalog.entries(in: category).isEmpty, category.title) }
    }

    func testEntriesAreFoundByShortNameOrNameAndRecognizedOnceAdded() throws {
        XCTAssertEqual(MCPCatalog.entry("notion")?.name, "Notion")
        XCTAssertEqual(MCPCatalog.entry("Hugging Face")?.id, "huggingface")
        XCTAssertEqual(MCPCatalog.entry("MONDAY.COM")?.id, "monday")
        XCTAssertNil(MCPCatalog.entry("nope"))
        let github = try XCTUnwrap(MCPCatalog.entry("github"))
        XCTAssertEqual(github.access, .ownClient(console: "https://github.com/settings/applications/new"))
        XCTAssertTrue(github.matches(.remote(name: "My GitHub", url: "https://API.githubcopilot.com/mcp/")), "the same address under another name")
        XCTAssertFalse(github.matches(MCPServerConfig(name: "GitHub", command: "npx")))
    }
}
