import CryptoKit
import Foundation

// Sign-in for remote MCP servers, as the MCP authorization spec (2025-06-18, with the 2025-11-25 discovery order)
// describes it: the server's 401 names its protected-resource metadata (RFC 9728), which names the authorization
// server, whose metadata (RFC 8414 or OpenID discovery) gives the endpoints. The client registers itself (RFC 7591)
// unless the user entered a client ID, then signs in through the browser with PKCE (S256), a loopback redirect and the
// server's address as `resource` (RFC 8707). Servers from before protected-resource metadata (2025-03-26) are found at
// their own origin, with `/authorize`, `/token` and `/register` as the last resort.

/// Optional OAuth settings for a server that does not register clients itself.
public struct MCPOAuthSettings: Codable, Equatable, Sendable {
    public var clientID: String
    /// `keychain:<account>`, or nil for a public client.
    public var clientSecret: String?
    /// Scopes to ask for; empty uses what the server asks for.
    public var scopes: [String]

    public init(clientID: String, clientSecret: String? = nil, scopes: [String] = []) {
        self.clientID = clientID; self.clientSecret = clientSecret; self.scopes = scopes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clientID = try c.decodeIfPresent(String.self, forKey: .clientID) ?? ""
        clientSecret = try c.decodeIfPresent(String.self, forKey: .clientSecret)
        scopes = try c.decodeIfPresent([String].self, forKey: .scopes) ?? []
    }
}

public enum MCPAuthError: Error, CustomStringConvertible, Equatable {
    case notRemote
    case noMetadata(String)
    case noClient
    case insecure(String)
    case denied(String)
    case stateMismatch
    case timedOut
    case invalidGrant(String)
    case http(Int, String)
    case portInUse(UInt16)

    public var description: String {
        switch self {
        case .notRemote: return "this app runs on this Mac and needs no sign-in"
        case .noMetadata(let m): return "could not find how to sign in to this server: \(m)"
        case .noClient: return "this server does not register apps itself; enter an OAuth client ID for it"
        case .insecure(let m): return "refused an insecure sign-in: \(m)"
        case .denied(let m): return "sign-in was not completed: \(m)"
        case .stateMismatch: return "the sign-in response did not match the request (possible forgery); stopped"
        case .timedOut: return "sign-in timed out"
        case .invalidGrant(let m): return "the sign-in expired or was revoked; sign in again (\(m))"
        case .http(let code, let m): return "the sign-in server answered \(code): \(m)"
        case .portInUse(let port): return "port \(port) on this Mac is in use, and your OAuth app's redirect address needs it; quit what is using it and try again"
        }
    }
}

/// One server's sign-in, as kept in the Keychain.
struct MCPStoredAuth: Codable, Equatable, Sendable {
    var issuer: String?
    var authorizationEndpoint: String
    var tokenEndpoint: String
    var clientID: String
    var clientSecret: String?
    /// `client_secret_basic`, `client_secret_post` or `none`.
    var tokenAuthMethod: String?
    /// The redirect a dynamically registered client was registered with (it is reused only with the same one).
    var registeredRedirect: String?
    var accessToken: String?
    var expiresAt: Date?
    var refreshToken: String?
    var scope: String?

    var hasUsableAccess: Bool {
        guard let accessToken, !accessToken.isEmpty else { return false }
        return expiresAt.map { $0 > Date().addingTimeInterval(60) } ?? true
    }
    var isSignedIn: Bool { hasUsableAccess || refreshToken != nil }
}

/// Every server's sign-in in one Keychain item (`mcp-oauth`), keyed by the server's address, so a reset removes them
/// together and renaming an app keeps its sign-in.
struct MCPTokenStore: Sendable {
    static let account = "mcp-oauth"
    private static let lock = NSLock()
    let secrets: SecretStore

    func all() -> [String: MCPStoredAuth] {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return read()
    }

    func load(_ key: String) -> MCPStoredAuth? { all()[key] }

    func save(_ key: String, _ auth: MCPStoredAuth?) {
        Self.lock.lock(); defer { Self.lock.unlock() }
        var entries = read()
        entries[key] = auth
        if entries.isEmpty { secrets.delete(Self.account); return }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        guard let data = try? enc.encode(entries) else { return }
        try? secrets.set(String(decoding: data, as: UTF8.self), account: Self.account)
    }

    private func read() -> [String: MCPStoredAuth] {
        guard let text = secrets.get(Self.account) else { return [:] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return (try? dec.decode([String: MCPStoredAuth].self, from: Data(text.utf8))) ?? [:]
    }
}

/// The parameters of a `WWW-Authenticate: Bearer …` challenge.
struct MCPAuthChallenge: Equatable, Sendable {
    var resourceMetadata: URL?
    var scope: String?
    var error: String?

    init(resourceMetadata: URL? = nil, scope: String? = nil, error: String? = nil) {
        self.resourceMetadata = resourceMetadata; self.scope = scope; self.error = error
    }

    /// Reads the Bearer challenge's parameters (quoted or bare values); nil when there is no header.
    init?(header: String?) {
        guard let header, !header.isEmpty else { return nil }
        var params: [String: String] = [:]
        let scalars = Array(header)
        var i = 0
        // Skip the scheme ("Bearer").
        while i < scalars.count, !scalars[i].isWhitespace { i += 1 }
        while i < scalars.count {
            while i < scalars.count, scalars[i].isWhitespace || scalars[i] == "," { i += 1 }
            var name = ""
            while i < scalars.count, scalars[i] != "=", !scalars[i].isWhitespace, scalars[i] != "," { name.append(scalars[i]); i += 1 }
            while i < scalars.count, scalars[i].isWhitespace { i += 1 }
            guard i < scalars.count, scalars[i] == "=" else { continue }
            i += 1
            while i < scalars.count, scalars[i].isWhitespace { i += 1 }
            var value = ""
            if i < scalars.count, scalars[i] == "\"" {
                i += 1
                while i < scalars.count, scalars[i] != "\"" {
                    if scalars[i] == "\\", i + 1 < scalars.count { i += 1 }
                    value.append(scalars[i]); i += 1
                }
                i += 1
            } else {
                while i < scalars.count, scalars[i] != ",", !scalars[i].isWhitespace { value.append(scalars[i]); i += 1 }
            }
            if !name.isEmpty { params[name.lowercased()] = value }
        }
        resourceMetadata = params["resource_metadata"].flatMap(URL.init(string:))
        scope = params["scope"].flatMap { $0.isEmpty ? nil : $0 }
        error = params["error"]
    }
}

/// The endpoints of the server that signs the user in.
struct MCPAuthServer: Equatable, Sendable {
    var issuer: String?
    var authorization: URL
    var token: URL
    var registration: URL?
    var tokenAuthMethods: [String]
    var checksIssuer: Bool
}

/// Signs in to one remote MCP server and keeps its tokens fresh. The transport asks it for a token before each
/// request and tells it when the server refused one.
public actor MCPOAuthClient: MCPAuthorizing {
    static let redirectPath = "/callback"
    /// The loopback port when signing in with an OAuth app the user created: it lists one redirect address, which some
    /// providers match exactly, port included.
    public static let ownClientPort: UInt16 = 47823
    /// The redirect address to register for an OAuth app the user creates.
    public static var ownClientRedirect: String { "http://127.0.0.1:\(ownClientPort)\(redirectPath)" }

    let config: MCPServerConfig
    let serverURL: URL
    /// The server's canonical address, sent as `resource` and used as the storage key.
    nonisolated let resource: String
    private let http: MCPHTTPClient
    private let secrets: SecretStore
    private let store: MCPTokenStore
    private var challenge: MCPAuthChallenge?
    private var refreshing: Task<String?, Never>?

    public init(config: MCPServerConfig, http: MCPHTTPClient = URLSessionMCPHTTPClient.shared, secrets: SecretStore = KeychainSecretStore()) throws {
        guard config.transport != .stdio, let url = URL(string: (config.url ?? "").trimmingCharacters(in: .whitespaces)), url.host?.isEmpty == false else {
            throw MCPAuthError.notRemote
        }
        self.config = config
        self.serverURL = url
        self.resource = Self.canonicalResource(url)
        self.http = http
        self.secrets = secrets
        self.store = MCPTokenStore(secrets: secrets)
    }

    public var isSignedIn: Bool { store.load(resource)?.isSignedIn ?? false }

    /// Forgets the tokens; a dynamically registered client is kept for the next sign-in.
    public func signOut() {
        guard var auth = store.load(resource) else { return }
        auth.accessToken = nil; auth.refreshToken = nil; auth.expiresAt = nil; auth.scope = nil
        store.save(resource, auth)
    }

    /// Forgets everything about this server, the client registration included.
    public func forget() { store.save(resource, nil) }

    // MARK: MCPAuthorizing

    func token() async -> String? {
        guard let auth = store.load(resource) else { return nil }
        if auth.hasUsableAccess { return auth.accessToken }
        return auth.refreshToken == nil ? nil : await refresh()
    }

    func rejected(_ token: String?, challenge header: String?) async -> String? {
        if let parsed = MCPAuthChallenge(header: header) { challenge = parsed }
        if challenge?.error == "insufficient_scope" { return nil }      // needs the user's consent to more
        guard let auth = store.load(resource) else { return nil }
        if auth.hasUsableAccess, let current = auth.accessToken, current != token { return current }    // renewed meanwhile
        guard auth.refreshToken != nil else { return nil }
        return await refresh()
    }

    /// One refresh at a time; concurrent callers share its result.
    private func refresh() async -> String? {
        if let running = refreshing { return await running.value }
        let task = Task { await self.performRefresh() }
        refreshing = task
        let token = await task.value
        refreshing = nil
        return token
    }

    private func performRefresh() async -> String? {
        guard var auth = store.load(resource), let refreshToken = auth.refreshToken else { return nil }
        do {
            let json = try await tokenRequest(auth, ["grant_type": "refresh_token", "refresh_token": refreshToken])
            Self.apply(json, to: &auth)
            store.save(resource, auth)
            return auth.accessToken
        } catch MCPAuthError.invalidGrant {
            auth.accessToken = nil; auth.refreshToken = nil; auth.expiresAt = nil
            store.save(resource, auth)
            return nil
        } catch {
            AppLog.shared.warning("MCP sign-in for \(config.name) could not be renewed: \(error)")
            return nil
        }
    }

    // MARK: Sign-in

    /// Signs in through the browser (`openURL`) and keeps the tokens. Waits up to `timeout` seconds for the redirect.
    public func signIn(openURL: @Sendable (URL) -> Void, timeout: TimeInterval = 300) async throws {
        let server = try await discover()
        let existing = store.load(resource)

        let receiver: LoopbackReceiver
        if let id = config.oauth?.clientID, !id.isEmpty {
            do { receiver = try await LoopbackReceiver.start(port: Self.ownClientPort) } catch { throw MCPAuthError.portInUse(Self.ownClientPort) }
        } else {
            // A dynamically registered client is reused with the same redirect, so the loopback port is tried again.
            let preferredPort = existing?.registeredRedirect.flatMap { URL(string: $0)?.port }.flatMap { UInt16(exactly: $0) }
            if let preferredPort, let bound = try? await LoopbackReceiver.start(port: preferredPort) { receiver = bound } else { receiver = try await LoopbackReceiver.start() }
        }
        defer { receiver.stop() }
        let redirect = "http://127.0.0.1:\(receiver.port)\(Self.redirectPath)"

        var auth = try await client(for: server, redirect: redirect, existing: existing)
        let verifier = Self.randomURLSafe(48)
        let state = Self.randomURLSafe(24)
        let challengeCode = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let scope = chosenScope()

        guard var comps = URLComponents(url: server.authorization, resolvingAgainstBaseURL: false) else { throw MCPAuthError.noMetadata("bad authorization address") }
        var items = comps.queryItems ?? []
        items += [
            .init(name: "response_type", value: "code"), .init(name: "client_id", value: auth.clientID),
            .init(name: "redirect_uri", value: redirect), .init(name: "code_challenge", value: challengeCode),
            .init(name: "code_challenge_method", value: "S256"), .init(name: "state", value: state),
            .init(name: "resource", value: resource),
        ]
        if let scope { items.append(.init(name: "scope", value: scope)) }
        comps.queryItems = items
        guard let authorizeURL = comps.url else { throw MCPAuthError.noMetadata("bad authorization address") }
        openURL(authorizeURL)

        let params = try await receiver.waitForCallback(timeout: timeout, timeoutError: MCPAuthError.timedOut)
        if let error = params["error"] { throw MCPAuthError.denied([error, params["error_description"]].compactMap { $0 }.joined(separator: ": ")) }
        guard params["state"] == state else { throw MCPAuthError.stateMismatch }
        // RFC 9207: a server that names itself in the redirect must name the issuer it was found as.
        if let iss = params["iss"], let issuer = server.issuer, iss != issuer { throw MCPAuthError.stateMismatch }
        if server.checksIssuer, params["iss"] == nil { throw MCPAuthError.denied("the server did not say who signed you in") }
        guard let code = params["code"] else { throw MCPAuthError.denied("no authorization code") }

        let json = try await tokenRequest(auth, ["grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "code_verifier": verifier])
        Self.apply(json, to: &auth)
        guard auth.accessToken != nil else { throw MCPAuthError.denied("no access token in the answer") }
        if auth.scope == nil { auth.scope = scope }
        store.save(resource, auth)
    }

    /// Scopes to ask for: the user's, else those in the server's challenge, else the resource's published ones.
    private func chosenScope() -> String? {
        if let configured = config.oauth?.scopes, !configured.isEmpty { return configured.joined(separator: " ") }
        if let scope = challenge?.scope { return scope }
        return discoveredScopes.isEmpty ? nil : discoveredScopes.joined(separator: " ")
    }
    private var discoveredScopes: [String] = []

    /// The client to sign in as: the configured one, the stored registration if it fits, or a new registration.
    private func client(for server: MCPAuthServer, redirect: String, existing: MCPStoredAuth?) async throws -> MCPStoredAuth {
        var auth = MCPStoredAuth(issuer: server.issuer, authorizationEndpoint: server.authorization.absoluteString, tokenEndpoint: server.token.absoluteString, clientID: "")
        if let settings = config.oauth, !settings.clientID.isEmpty {
            auth.clientID = settings.clientID
            if let ref = settings.clientSecret, !ref.isEmpty {
                guard let secret = MCPSecrets.resolve(ref, secrets: secrets) else { throw MCPAuthError.denied("no Keychain item for the client secret") }
                auth.clientSecret = secret
                auth.tokenAuthMethod = server.tokenAuthMethods == ["client_secret_basic"] ? "client_secret_basic" : "client_secret_post"
            } else { auth.tokenAuthMethod = "none" }
            return auth
        }
        if let existing, existing.tokenEndpoint == auth.tokenEndpoint, existing.registeredRedirect == redirect, !existing.clientID.isEmpty {
            auth.clientID = existing.clientID; auth.clientSecret = existing.clientSecret
            auth.tokenAuthMethod = existing.tokenAuthMethod; auth.registeredRedirect = redirect
            return auth
        }
        guard let registration = server.registration else { throw MCPAuthError.noClient }
        var body: JSONObject = [
            "client_name": "Offload", "redirect_uris": [.string(redirect)],
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
            "token_endpoint_auth_method": "none", "application_type": "native",
        ]
        if let scope = chosenScope() { body["scope"] = .string(scope) }
        var request = URLRequest(url: registration, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(JSONValue.object(body).jsonText.utf8)
        let response = try await http.open(request)
        let data = try await response.collect(limit: 1 << 20)
        let json = JSONValue(jsonText: String(decoding: data, as: UTF8.self)) ?? .null
        guard (200..<300).contains(response.status), let clientID = json["client_id"]?.asString, !clientID.isEmpty else {
            throw MCPAuthError.http(response.status, json["error_description"]?.asString ?? json["error"]?.asString ?? "could not register Offload with the server")
        }
        auth.clientID = clientID
        auth.clientSecret = json["client_secret"]?.asString
        auth.tokenAuthMethod = json["token_endpoint_auth_method"]?.asString ?? (auth.clientSecret == nil ? "none" : "client_secret_post")
        auth.registeredRedirect = redirect
        return auth
    }

    // MARK: Discovery

    /// Finds the authorization server: protected-resource metadata (from the challenge, else the well-known
    /// addresses), then its metadata; for older servers, the server's own origin.
    func discover() async throws -> MCPAuthServer {
        if challenge == nil { await probe() }
        var issuers: [URL] = []
        var foundResource = false
        let candidates = challenge?.resourceMetadata.map { [$0] } ?? Self.resourceMetadataURLs(serverURL)
        for candidate in candidates {
            guard candidate.isSecureForMCP else { throw MCPAuthError.insecure(candidate.absoluteString) }
            guard let prm = await getJSON(candidate) else { continue }
            if let named = prm["resource"]?.asString, URL(string: named)?.mcpOrigin != serverURL.mcpOrigin {
                throw MCPAuthError.insecure("the server's sign-in details are for another site (\(named))")
            }
            issuers = (prm["authorization_servers"]?.asArray ?? []).compactMap { $0.asString.flatMap(URL.init(string:)) }
            discoveredScopes = prm["scopes_supported"]?.asArray?.compactMap(\.asString) ?? []
            foundResource = true
            break
        }
        let legacy = issuers.isEmpty
        if legacy {
            guard let origin = URL(string: serverURL.mcpOrigin) else { throw MCPAuthError.noMetadata("bad address") }
            issuers = [origin]
        }
        for issuer in issuers {
            guard issuer.isSecureForMCP else { throw MCPAuthError.insecure(issuer.absoluteString) }
            for candidate in Self.authServerMetadataURLs(issuer) {
                guard let meta = await getJSON(candidate),
                      let authorization = meta["authorization_endpoint"]?.asString.flatMap(URL.init(string:)),
                      let token = meta["token_endpoint"]?.asString.flatMap(URL.init(string:)) else { continue }
                guard authorization.isSecureForMCP, token.isSecureForMCP else { throw MCPAuthError.insecure("the sign-in server's addresses are not https") }
                if let methods = meta["code_challenge_methods_supported"]?.asArray?.compactMap(\.asString), !methods.contains("S256") {
                    throw MCPAuthError.insecure("the sign-in server does not support PKCE (S256)")
                }
                let registration = meta["registration_endpoint"]?.asString.flatMap(URL.init(string:))
                if let registration, !registration.isSecureForMCP { throw MCPAuthError.insecure(registration.absoluteString) }
                return MCPAuthServer(
                    issuer: meta["issuer"]?.asString, authorization: authorization, token: token, registration: registration,
                    tokenAuthMethods: meta["token_endpoint_auth_methods_supported"]?.asArray?.compactMap(\.asString) ?? [],
                    checksIssuer: meta["authorization_response_iss_parameter_supported"]?.asBool == true)
            }
        }
        if legacy, !foundResource, let origin = URL(string: serverURL.mcpOrigin) {
            // 2025-03-26 servers without metadata: the default endpoints at the server's origin.
            return MCPAuthServer(issuer: nil, authorization: origin.appendingPathComponent("authorize"), token: origin.appendingPathComponent("token"),
                                 registration: origin.appendingPathComponent("register"), tokenAuthMethods: [], checksIssuer: false)
        }
        throw MCPAuthError.noMetadata("no sign-in server metadata was found")
    }

    /// Sends an unauthenticated `initialize` to read the server's challenge.
    private func probe() async {
        var request = URLRequest(url: serverURL, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let hello: JSONValue = ["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [
            "protocolVersion": .string(MCPConnection.protocolVersion), "capabilities": [:],
            "clientInfo": ["name": "offload", "version": .string(MCPConnection.clientVersion)],
        ]]
        request.httpBody = Data(hello.jsonText.utf8)
        guard let response = try? await http.open(request) else { return }
        challenge = MCPAuthChallenge(header: response.header("www-authenticate")) ?? MCPAuthChallenge()
        _ = try? await response.collect(limit: 64 << 10)
    }

    private func getJSON(_ url: URL) async -> JSONObject? {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(MCPConnection.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        guard let response = try? await http.open(request), response.status == 200,
              let data = try? await response.collect(limit: 1 << 20) else { return nil }
        return JSONValue(jsonText: String(decoding: data, as: UTF8.self))?.asObject
    }

    // MARK: Tokens

    private func tokenRequest(_ auth: MCPStoredAuth, _ form: [String: String]) async throws -> JSONObject {
        guard let url = URL(string: auth.tokenEndpoint), url.isSecureForMCP else { throw MCPAuthError.insecure(auth.tokenEndpoint) }
        var fields = form
        fields["resource"] = resource
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch (auth.tokenAuthMethod, auth.clientSecret) {
        case ("client_secret_basic", let secret?):
            let pair = "\(GoogleAuth.formEncode(auth.clientID)):\(GoogleAuth.formEncode(secret))"
            request.setValue("Basic \(Data(pair.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        case (_, let secret?):
            fields["client_id"] = auth.clientID
            fields["client_secret"] = secret
        default:
            fields["client_id"] = auth.clientID
        }
        request.httpBody = Data(fields.sorted { $0.key < $1.key }.map { "\(GoogleAuth.formEncode($0.key))=\(GoogleAuth.formEncode($0.value))" }.joined(separator: "&").utf8)
        let response = try await http.open(request)
        let data = try await response.collect(limit: 1 << 20)
        let json = JSONValue(jsonText: String(decoding: data, as: UTF8.self))?.asObject ?? [:]
        guard response.status == 200 else {
            let message = json["error_description"]?.asString ?? json["error"]?.asString ?? "HTTP \(response.status)"
            if json["error"]?.asString == "invalid_grant" { throw MCPAuthError.invalidGrant(message) }
            throw MCPAuthError.http(response.status, message)
        }
        return json
    }

    static func apply(_ json: JSONObject, to auth: inout MCPStoredAuth) {
        if let token = json["access_token"]?.asString { auth.accessToken = token }
        if let refresh = json["refresh_token"]?.asString { auth.refreshToken = refresh }      // rotated, or kept
        auth.expiresAt = json["expires_in"]?.asDouble.map { Date().addingTimeInterval($0) }
        if let scope = json["scope"]?.asString { auth.scope = scope }
    }

    // MARK: Addresses

    /// The server's address with scheme and host in lower case and no fragment, as RFC 8707 wants it.
    static func canonicalResource(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        c.scheme = c.scheme?.lowercased()
        c.host = c.host?.lowercased()
        c.fragment = nil
        if c.path == "/" { c.path = "" }
        return c.string ?? url.absoluteString
    }

    /// RFC 9728 addresses: the path-specific one first, then the origin's.
    static func resourceMetadataURLs(_ server: URL) -> [URL] {
        let origin = server.mcpOrigin
        let path = server.path.hasSuffix("/") ? String(server.path.dropLast()) : server.path
        var out: [String] = []
        if !path.isEmpty { out.append("\(origin)/.well-known/oauth-protected-resource\(path)") }
        out.append("\(origin)/.well-known/oauth-protected-resource")
        return out.compactMap(URL.init(string:))
    }

    /// RFC 8414 and OpenID discovery addresses for an issuer, in the order the MCP spec gives.
    static func authServerMetadataURLs(_ issuer: URL) -> [URL] {
        let origin = issuer.mcpOrigin
        let path = issuer.path.hasSuffix("/") ? String(issuer.path.dropLast()) : issuer.path
        let out = path.isEmpty
            ? ["\(origin)/.well-known/oauth-authorization-server", "\(origin)/.well-known/openid-configuration"]
            : ["\(origin)/.well-known/oauth-authorization-server\(path)", "\(origin)/.well-known/openid-configuration\(path)", "\(origin)\(path)/.well-known/openid-configuration"]
        return out.compactMap(URL.init(string:))
    }

    static func base64URL(_ d: Data) -> String { GoogleAuth.base64URL(d) }
    static func randomURLSafe(_ bytes: Int) -> String { GoogleAuth.randomURLSafe(bytes) }
}

/// Signing in and out of remote apps, for Settings and the command line.
public enum MCPAuth {
    public static func signIn(_ config: MCPServerConfig, openURL: @escaping @Sendable (URL) -> Void, secrets: SecretStore = KeychainSecretStore()) async throws {
        try await MCPOAuthClient(config: config, secrets: secrets).signIn(openURL: openURL)
    }

    public static func signOut(_ config: MCPServerConfig, secrets: SecretStore = KeychainSecretStore()) async {
        await (try? MCPOAuthClient(config: config, secrets: secrets))?.signOut()
    }

    /// Forgets the sign-in and the client registration, when an app is removed.
    public static func forget(_ config: MCPServerConfig, secrets: SecretStore = KeychainSecretStore()) async {
        await (try? MCPOAuthClient(config: config, secrets: secrets))?.forget()
    }

    public static func isSignedIn(_ config: MCPServerConfig, secrets: SecretStore = KeychainSecretStore()) async -> Bool {
        guard let client = try? MCPOAuthClient(config: config, secrets: secrets) else { return false }
        return await client.isSignedIn
    }
}

/// Values written as `keychain:<account>` in an app's settings.
public enum MCPSecrets {
    public static let prefix = "keychain:"

    /// The value itself, or the Keychain item it names; nil when that item is missing.
    public static func resolve(_ value: String, secrets: SecretStore) -> String? {
        guard value.hasPrefix(prefix) else { return value }
        return secrets.get(String(value.dropFirst(prefix.count)))
    }

    /// The Keychain accounts an app's settings refer to.
    public static func accounts(in config: MCPServerConfig) -> [String] {
        let values = Array(config.env.values) + Array(config.headers.values) + [config.oauth?.clientSecret].compactMap { $0 }
        return values.compactMap { value in
            if value.hasPrefix(prefix) { return String(value.dropFirst(prefix.count)) }
            // "Bearer keychain:token" in a header
            guard let range = value.range(of: prefix) else { return nil }
            return String(value[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
    }

    /// Resolves every value, including a `keychain:` reference after a word ("Bearer keychain:token"); throws naming
    /// the first missing item.
    static func resolveAll(_ values: [String: String], secrets: SecretStore, what: String) throws -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in values {
            if let range = value.range(of: prefix) {
                let account = String(value[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                guard let secret = secrets.get(account) else { throw MCPClientError.spawnFailed("no Keychain item '\(account)' for \(what) \(key)") }
                out[key] = String(value[..<range.lowerBound]) + secret
            } else { out[key] = value }
        }
        return out
    }
}
