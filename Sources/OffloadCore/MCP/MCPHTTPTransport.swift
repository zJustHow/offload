import Foundation

// Remote MCP servers over the Streamable HTTP transport (protocol 2025-03-26 and later). It feeds `MCPConnection`
// through the same line-based `MCPTransport` as a child process does: every JSON-RPC message the server sends, from
// any response body or event stream, becomes one element of `incoming`. The older HTTP+SSE transport (2024-11-05) is
// not supported; the servers checked have retired it.

// MARK: - HTTP plumbing

/// The start of an HTTP response; the body arrives as the server sends it (an event stream stays open).
public struct MCPHTTPResponse: Sendable {
    public var status: Int
    /// Header names in lower case.
    public var headers: [String: String]
    public var body: AsyncThrowingStream<Data, Error>

    public init(status: Int, headers: [String: String] = [:], body: AsyncThrowingStream<Data, Error>) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        self.body = body
    }

    /// A response whose whole body is `data`.
    public init(status: Int, headers: [String: String] = [:], data: Data = Data()) {
        self.init(status: status, headers: headers, body: AsyncThrowingStream { c in
            if !data.isEmpty { c.yield(data) }
            c.finish()
        })
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// The media type without parameters, in lower case ("text/event-stream").
    public var mediaType: String {
        (header("content-type") ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
    }

    /// Reads the whole body, refusing more than `limit` bytes.
    public func collect(limit: Int = 8 << 20) async throws -> Data {
        var out = Data()
        for try await chunk in body {
            out.append(chunk)
            if out.count > limit { throw MCPClientError.protocolViolation("the reply is larger than \(limit / 1024) KB") }
        }
        return out
    }
}

/// Sends the HTTP requests of remote MCP servers and their sign-in; injectable, so tests can play a server.
public protocol MCPHTTPClient: Sendable {
    func open(_ request: URLRequest) async throws -> MCPHTTPResponse
}

/// `URLSession` with an ephemeral configuration (no cookies, cache or stored credentials). The body is passed on a
/// line at a time, so events of a stream that stays open arrive as they are sent.
public final class URLSessionMCPHTTPClient: MCPHTTPClient, @unchecked Sendable {
    public static let shared = URLSessionMCPHTTPClient()
    private let session: URLSession

    public init() {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.timeoutIntervalForResource = 7 * 24 * 3_600     // event streams stay open; each request sets its idle timeout
        session = URLSession(configuration: c)
    }

    public func open(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let (bytes, response) = try await session.bytes(for: request, delegate: RedirectGuard())
        guard let http = response as? HTTPURLResponse else { throw MCPClientError.protocolViolation("not an HTTP response") }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields { if let key = key as? String { headers[key.lowercased()] = "\(value)" } }
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let reader = Task {
                do {
                    var chunk = Data()
                    chunk.reserveCapacity(4_096)
                    for try await byte in bytes {
                        chunk.append(byte)
                        if byte == 0x0A || chunk.count >= 4_096 { continuation.yield(chunk); chunk.removeAll(keepingCapacity: true) }
                    }
                    if !chunk.isEmpty { continuation.yield(chunk) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in reader.cancel(); bytes.task.cancel() }
        }
        return MCPHTTPResponse(status: http.statusCode, headers: headers, body: body)
    }

    /// Drops the `Authorization` header when a redirect leaves the origin, as browsers do, so a server cannot forward
    /// the user's token to another site.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            var next = request
            if let from = task.originalRequest?.url, let to = request.url, from.mcpOrigin != to.mcpOrigin {
                next.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            completionHandler(next)
        }
    }
}

extension URL {
    /// `scheme://host[:port]` in lower case, the unit browsers and OAuth compare.
    var mcpOrigin: String {
        let scheme = (self.scheme ?? "").lowercased()
        let host = (self.host ?? "").lowercased()
        return port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }

    /// Whether the address may carry the user's tokens: https anywhere, plain http only to this Mac.
    var isSecureForMCP: Bool {
        switch scheme?.lowercased() {
        case "https": return host?.isEmpty == false
        case "http": return isLoopbackHost
        default: return false
        }
    }
}

// MARK: - Server-sent events

/// One event of a `text/event-stream`.
struct SSEEvent: Equatable, Sendable {
    var event: String
    var data: String
    var id: String?
}

/// Incremental parser for `text/event-stream` (the WHATWG rules: LF, CR or CRLF line ends, even split across chunks;
/// comments; multi-line data; `id` and `retry`). An event left unfinished when the stream ends is dropped.
struct SSEParser {
    static let maxEventBytes = 16 << 20

    private var line = Data()
    private var afterCR = false
    private var firstLine = true
    private var dataLines: [String] = []
    private var dataBytes = 0
    private var eventType = ""
    private(set) var lastEventID: String?
    /// The reconnection delay the server asked for, in milliseconds.
    private(set) var retry: Int?

    mutating func feed(_ chunk: Data) throws -> [SSEEvent] {
        var events: [SSEEvent] = []
        for byte in chunk {
            if afterCR {
                afterCR = false
                if byte == 0x0A { continue }       // the LF of a CRLF
            }
            if byte == 0x0A || byte == 0x0D {
                afterCR = byte == 0x0D
                if let event = try process(line) { events.append(event) }
                line.removeAll(keepingCapacity: true)
            } else {
                line.append(byte)
                if line.count > Self.maxEventBytes { throw MCPClientError.protocolViolation("an event is larger than \(Self.maxEventBytes >> 20) MB") }
            }
        }
        return events
    }

    private mutating func process(_ raw: Data) throws -> SSEEvent? {
        var text = String(decoding: raw, as: UTF8.self)
        if firstLine {
            firstLine = false
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        }
        if text.isEmpty {
            defer { dataLines = []; dataBytes = 0; eventType = "" }
            let data = dataLines.joined(separator: "\n")
            guard !dataLines.isEmpty, !data.isEmpty else { return nil }
            return SSEEvent(event: eventType.isEmpty ? "message" : eventType, data: data, id: lastEventID)
        }
        if text.hasPrefix(":") { return nil }       // a comment, often a keep-alive
        let field: Substring
        var value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            value = text[text.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(text)
            value = ""
        }
        switch field {
        case "event": eventType = String(value)
        case "data":
            dataLines.append(String(value))
            dataBytes += value.utf8.count
            if dataBytes > Self.maxEventBytes { throw MCPClientError.protocolViolation("an event is larger than \(Self.maxEventBytes >> 20) MB") }
        case "id": if !value.contains("\u{0}") { lastEventID = String(value) }
        case "retry": if let ms = Int(value), ms >= 0 { retry = ms }
        default: break
        }
        return nil
    }
}

// MARK: - Authorization hook

/// Supplies bearer tokens to an HTTP transport and renews them when the server refuses one (`MCPOAuthClient`).
protocol MCPAuthorizing: Sendable {
    /// The token to send, or nil to send none.
    func token() async -> String?
    /// Called when the server answered 401 (or 403 for missing scope) to `token`, with its `WWW-Authenticate` header.
    /// Returns a different token to retry with once, or nil when the user has to sign in.
    func rejected(_ token: String?, challenge: String?) async -> String?
}

/// Opens once, or fails once; later waiters get the same outcome.
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<Void, Error>?
    private var waiters: [CheckedContinuation<Void, Error>] = []

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; if case .success = outcome { return true }; return false }

    func open() { settle(.success(())) }
    func fail(_ error: Error) { settle(.failure(error)) }

    private func settle(_ result: Result<Void, Error>) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = result
        let waiting = waiters
        waiters = []
        lock.unlock()
        waiting.forEach { $0.resume(with: result) }
    }

    func wait() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let outcome { lock.unlock(); c.resume(with: outcome) } else { waiters.append(c); lock.unlock() }
        }
    }
}

// MARK: - Transport

/// A remote MCP server over HTTP.
///
/// Streamable HTTP: every message is a POST to the server's address; a request's answer comes back as JSON or as an
/// event stream that may carry the server's own requests and notifications first. The session ID the server gives
/// with its answer to `initialize` and the negotiated protocol version are sent with every later request. After the
/// handshake a GET opens a stream for messages the server sends unprompted (servers may refuse with 405). A 404 for a
/// known session means it expired: the request fails with `sessionExpired` and the connection starts a new session.
///
/// Failures of a request become a JSON-RPC error for its ID (tagged in `data.offloadTransport`), so the connection
/// reports them like any server error.
final class MCPHTTPTransport: MCPTransport, @unchecked Sendable {
    let incoming: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    let url: URL
    private let client: MCPHTTPClient
    private let headers: [String: String]
    private let authorizer: MCPAuthorizing?
    private let timeout: TimeInterval

    private let lock = NSLock()
    private var sessionID: String?
    private var protocolVersion: String?
    private var closed = false
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var problems: [String] = []
    private var listening = false
    /// Opens when `notifications/initialized` has been delivered; later messages wait for it, so HTTP's lack of
    /// ordering cannot put a request ahead of the end of the handshake.
    private let handshake = AsyncGate()

    /// Fails for an address that is not https (plain http only to this Mac).
    init(config: MCPServerConfig, client: MCPHTTPClient, headers: [String: String], authorizer: MCPAuthorizing?) throws {
        let address = (config.url ?? "").trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: address), url.host?.isEmpty == false, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw MCPClientError.spawnFailed("'\(address)' is not a web address")
        }
        guard url.isSecureForMCP else { throw MCPClientError.spawnFailed("only https:// addresses can be used, except for servers on this Mac") }
        var cont: AsyncStream<String>.Continuation!
        incoming = AsyncStream { cont = $0 }
        continuation = cont
        self.url = url
        self.client = client
        self.headers = headers
        self.authorizer = authorizer
        self.timeout = config.timeoutSeconds
    }

    // MARK: State

    private var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
    var currentSessionID: String? { lock.lock(); defer { lock.unlock() }; return sessionID }

    var diagnostics: String { lock.lock(); defer { lock.unlock() }; return problems.suffix(3).joined(separator: "; ") }

    private func note(_ problem: String) {
        lock.lock(); problems.append(problem); if problems.count > 10 { problems.removeFirst() }; lock.unlock()
    }

    private func spawn(_ work: @escaping @Sendable () async -> Void) {
        let id = UUID()
        lock.lock()
        guard !closed else { lock.unlock(); return }
        tasks[id] = Task { [weak self] in
            await work()
            self?.finished(id)
        }
        lock.unlock()
    }

    private func finished(_ id: UUID) { lock.lock(); tasks[id] = nil; lock.unlock() }

    // MARK: MCPTransport

    func send(_ line: String) throws {
        if isClosed { throw MCPClientError.closed(diagnostics) }
        let message = JSONValue(jsonText: line)
        let id = message?["id"], method = message?["method"]?.asString
        spawn { await self.deliver(line, id: id, method: method) }
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let running = Array(tasks.values)
        tasks = [:]
        let session = sessionID
        let version = protocolVersion
        lock.unlock()
        running.forEach { $0.cancel() }
        handshake.fail(MCPClientError.closed(""))
        continuation.finish()
        if let session {
            // Ends the session on the server; best effort.
            let (client, url, headers, authorizer) = (self.client, self.url, self.headers, self.authorizer)
            Task.detached {
                var request = URLRequest(url: url, timeoutInterval: 10)
                request.httpMethod = "DELETE"
                for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
                if let token = await authorizer?.token() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
                request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
                if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
                _ = try? await client.open(request).collect(limit: 64 << 10)
            }
        }
    }

    // MARK: Sending

    private enum Failure: Error {
        case authorization(String)
        case sessionExpired
        case http(Int, String)
    }

    private func deliver(_ body: String, id: JSONValue?, method: String?) async {
        let isRequest = id != nil && method != nil
        do {
            switch method {
            case "initialize": break
            case "notifications/initialized": break
            default: try await handshake.wait()
            }
            try await post(body, requestID: isRequest ? id : nil, method: method)
            if method == "notifications/initialized" { handshake.open(); startListening() }
        } catch {
            if method == "notifications/initialized" { handshake.open() }
            if isClosed { return }
            fail(id: isRequest ? id : nil, error)
        }
    }

    private func post(_ body: String, requestID: JSONValue?, method: String?) async throws {
        var authRetried = false
        while true {
            var request = URLRequest(url: url, timeoutInterval: max(timeout, 10))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            let token = await authorizer?.token()
            prepare(&request, token: token, sendVersion: method != "initialize")
            request.httpBody = Data(body.utf8)
            let response = try await client.open(request)
            if method == "initialize", let session = response.header("mcp-session-id"), !session.isEmpty {
                lock.withLock { sessionID = session }
            }
            let challenge = response.header("www-authenticate")
            if Self.refusesToken(status: response.status, challenge: challenge) {
                _ = try? await response.collect(limit: 64 << 10)
                if !authRetried, let authorizer, let fresh = await authorizer.rejected(token, challenge: challenge), fresh != token {
                    authRetried = true
                    continue
                }
                throw Failure.authorization(Self.signInMessage(status: response.status, challenge: challenge))
            }
            switch response.status {
            case 200..<300:
                try await consume(response, requestID: requestID, initialize: method == "initialize")
                return
            case 403:
                _ = try? await response.collect(limit: 64 << 10)
                throw Failure.http(403, "the server refused access")
            case 404 where method != "initialize" && currentSessionID != nil:
                _ = try? await response.collect(limit: 64 << 10)
                throw Failure.sessionExpired
            default:
                let text = String(decoding: (try? await response.collect(limit: 64 << 10)) ?? Data(), as: UTF8.self)
                throw Failure.http(response.status, Self.oneLine(text, limit: 200))
            }
        }
    }

    private func prepare(_ request: inout URLRequest, token: String?, sendVersion: Bool) {
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        lock.lock()
        let session = sessionID
        let version = protocolVersion
        lock.unlock()
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        if sendVersion, let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
    }

    /// Passes on the messages in a POST's response: one JSON message (or a batch), or an event stream that ends after
    /// the answer to `requestID`.
    private func consume(_ response: MCPHTTPResponse, requestID: JSONValue?, initialize: Bool) async throws {
        switch response.mediaType {
        case "text/event-stream":
            var parser = SSEParser()
            var answered = false
            do {
                for try await chunk in response.body {
                    for event in try parser.feed(chunk) where event.event == "message" {
                        if isClosed { return }
                        if let id = requestID, Self.isAnswer(event.data, to: id) { answered = true }
                        emit(event.data, initialize: initialize)
                    }
                    if answered { break }
                }
            } catch { if !answered { throw error } }
            if requestID != nil, !answered { throw Failure.http(0, "the server ended the stream without answering") }
        default:
            let data = try await response.collect()
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                if requestID != nil { throw Failure.http(response.status, "the server sent an empty reply") }
                return
            }
            guard let value = JSONValue(jsonText: text) else { throw MCPClientError.protocolViolation("the reply is not JSON") }
            for message in value.asArray ?? [value] { emit(message.jsonText, initialize: initialize) }
        }
    }

    /// Passes one message to the connection; from the answer to `initialize`, remembers the protocol version.
    private func emit(_ text: String, initialize: Bool = false) {
        if initialize, let version = JSONValue(jsonText: text)?["result"]?["protocolVersion"]?.asString {
            lock.withLock { protocolVersion = version }
        }
        guard !isClosed else { return }
        continuation.yield(text)
    }

    private static func isAnswer(_ text: String, to id: JSONValue) -> Bool {
        guard let message = JSONValue(jsonText: text), message["method"] == nil else { return false }
        return message["id"] == id
    }

    /// Reports a failed request as a JSON-RPC error for its ID; an expired session also closes the transport, so the
    /// connection starts a new one.
    private func fail(id: JSONValue?, _ error: Error) {
        let (kind, message): (String, String)
        switch error {
        case Failure.authorization(let m): (kind, message) = ("authorization", m)
        case Failure.sessionExpired: (kind, message) = ("session", "the server ended the session")
        case Failure.http(let status, let text): (kind, message) = ("http", status == 0 ? text : "HTTP \(status)" + (text.isEmpty ? "" : ": \(text)"))
        case let e as MCPClientError: (kind, message) = ("http", e.description)
        default: (kind, message) = ("http", error.localizedDescription)
        }
        note(message)
        if let id {
            let reply: JSONValue = ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": .string(message), "data": ["offloadTransport": .string(kind)]]]
            continuation.yield(reply.jsonText)
        }
        if kind == "session" { shutDownQuietly() }
    }

    /// Closes without ending the session on the server (it already has).
    private func shutDownQuietly() {
        lock.lock()
        closed = true
        let running = Array(tasks.values)
        tasks = [:]
        lock.unlock()
        running.forEach { $0.cancel() }
        handshake.fail(MCPClientError.closed("session ended"))
        continuation.finish()
    }

    // MARK: Streams the server opens

    /// Streamable HTTP: the GET stream for messages the server sends on its own (list changes, sampling). Reconnects
    /// with `Last-Event-ID` after a drop, a few times; a 405 means the server offers none.
    private func startListening() {
        lock.lock()
        guard !listening, !closed else { lock.unlock(); return }
        listening = true
        lock.unlock()
        spawn { await self.listen() }
    }

    private func listen() async {
        var lastEventID: String?
        var delayMS = 1_000
        var failures = 0
        var authRetried = false
        while !isClosed, !Task.isCancelled {
            var request = URLRequest(url: url, timeoutInterval: 24 * 3_600)
            request.httpMethod = "GET"
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            let token = await authorizer?.token()
            prepare(&request, token: token, sendVersion: true)
            if let lastEventID { request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID") }
            do {
                let response = try await client.open(request)
                if Self.refusesToken(status: response.status, challenge: response.header("www-authenticate")), !authRetried, let authorizer,
                   let fresh = await authorizer.rejected(token, challenge: response.header("www-authenticate")), fresh != token {
                    authRetried = true
                    continue
                }
                guard response.status == 200, response.mediaType == "text/event-stream" else {
                    _ = try? await response.collect(limit: 64 << 10)
                    return      // 405: no such stream; anything else: not worth retrying
                }
                failures = 0
                var parser = SSEParser()
                for try await chunk in response.body {
                    for event in try parser.feed(chunk) where event.event == "message" { emit(event.data) }
                    lastEventID = parser.lastEventID ?? lastEventID
                    if let retry = parser.retry { delayMS = min(max(retry, 100), 60_000) }
                }
            } catch {
                if isClosed || Task.isCancelled { return }
                failures += 1
            }
            if failures >= 5 { note("the server's event stream kept failing"); return }
            try? await Task.sleep(nanoseconds: UInt64(delayMS) * 1_000_000 * UInt64(failures + 1))
        }
    }

    // MARK: Messages

    /// Whether the server refused the token (or its absence): a 401; a 403 asking for more scope; or a 400/403 whose
    /// Bearer challenge says `invalid_token` (GitHub answers a malformed token with 400 and that challenge).
    static func refusesToken(status: Int, challenge: String?) -> Bool {
        if status == 401 { return true }
        guard status == 400 || status == 403, let parsed = MCPAuthChallenge(header: challenge) else { return false }
        return parsed.error == "invalid_token" || (status == 403 && parsed.error == "insufficient_scope")
    }

    static func signInMessage(status: Int, challenge: String?) -> String {
        if (challenge ?? "").contains("insufficient_scope") { return "needs more access than this sign-in allows; sign in again" }
        return "needs sign-in (HTTP \(status))"
    }

    static func oneLine(_ text: String, limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}
