import Foundation

/// The parts of Ollama's own API (beside the OpenAI-compatible one models are used through) needed to set up local
/// models from the app: whether a server is running, which models it has, and downloading one with progress.
public struct OllamaClient: Sendable {
    public static let defaultBase = URL(string: "http://127.0.0.1:11434")!
    /// Where configured profiles reach Ollama's models (`OpenAICompatibleModel`, `OpenAICompatibleEmbedder`).
    public static let openAIBase = "http://localhost:11434/v1"
    public static let downloadPage = URL(string: "https://ollama.com/download")!

    public let base: URL
    let session: URLSession

    public init(base: URL = defaultBase, session: URLSession = .shared) { self.base = base; self.session = session }

    public struct Model: Sendable, Equatable {
        public var name: String
        /// Bytes on disk.
        public var size: Int64
        public var isEmbedding: Bool
    }

    /// One line of a download's progress: what it is doing, and how far into the current part it is.
    public struct PullProgress: Sendable, Equatable {
        public var status: String
        public var completed: Int64?
        public var total: Int64?
        public var fraction: Double? {
            guard let completed, let total, total > 0 else { return nil }
            return min(1, Double(completed) / Double(total))
        }
    }

    /// The running server's version, or nil when none answers within `timeout`.
    public func version(timeout: TimeInterval = 1) async -> String? {
        var req = URLRequest(url: base.appendingPathComponent("api/version"))
        req.timeoutInterval = timeout
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["version"] as? String ?? "?"
    }

    /// The models downloaded, by name as the app keeps it (`qwen3.5:4b`, `embeddinggemma`; see `canonicalName`).
    public func models(timeout: TimeInterval = 2) async throws -> [Model] {
        var req = URLRequest(url: base.appendingPathComponent("api/tags"))
        req.timeoutInterval = timeout
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any], let models = obj["models"] as? [[String: Any]]
        else { throw LLMError.badResponse("Ollama did not list its models") }
        return models.compactMap { m in
            guard let name = m["name"] as? String else { return nil }
            let size = (m["size"] as? NSNumber)?.int64Value ?? 0
            return Model(name: Self.canonicalName(name), size: size, isEmbedding: Self.isEmbeddingModel(name))
        }
    }

    /// Downloads `name`, calling `progress` for each line Ollama streams. Ollama reports some failures inside a
    /// successful response, so every line is checked; a stream that ends without `success` is a failure too.
    public func pull(_ name: String, progress: @Sendable (PullProgress) -> Void) async throws {
        var req = URLRequest(url: base.appendingPathComponent("api/pull"))
        req.httpMethod = "POST"
        req.timeoutInterval = 3_600
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["model": name, "stream": true])
        let (bytes, resp) = try await session.bytes(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = ""
            for try await line in bytes.lines { body += line }
            throw LLMError.http(status: status, body: body)
        }
        for try await line in bytes.lines {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if let error = obj["error"] as? String { throw LLMError.badResponse(error) }
            let step = PullProgress(status: obj["status"] as? String ?? "", completed: (obj["completed"] as? NSNumber)?.int64Value,
                                    total: (obj["total"] as? NSNumber)?.int64Value)
            progress(step)
            if step.status == "success" { return }
        }
        throw LLMError.badResponse("the download of \(name) stopped before it finished")
    }

    /// Whether `name` is an embedding model, by the names Ollama's embedding models go by.
    public static func isEmbeddingModel(_ name: String) -> Bool {
        let base = name.lowercased().split(separator: ":").first.map(String.init) ?? name.lowercased()
        return base.contains("embed") || ["bge-m3", "bge-large", "all-minilm", "paraphrase-multilingual", "granite-embedding"].contains(base)
    }

    /// Whether `baseURL` (a profile's) is Ollama's on this Mac.
    public static func serves(_ baseURL: String?) -> Bool {
        guard let url = baseURL.flatMap(URL.init(string:)), let host = url.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) && url.port == defaultBase.port
    }

    /// `name` without Ollama's default `:latest` tag. `embeddinggemma` and `embeddinggemma:latest` are one model, but
    /// an embedder's name keys its vectors, so a setting must spell it one way or the same cases are embedded twice.
    public static func canonicalName(_ name: String) -> String {
        name.hasSuffix(":latest") ? String(name.dropLast(":latest".count)) : name
    }

    /// Whether `installed` (as `models` lists them) includes `name`, with or without the `:latest` tag.
    public static func includes(_ installed: [Model], _ name: String) -> Bool {
        installed.contains { canonicalName($0.name) == canonicalName(name) }
    }
}

/// The small local models suggested for the two jobs one fits: reading notifications and the screen, and finding
/// earlier cases like a new one.
public struct RecommendedLocalModel: Sendable, Identifiable, Equatable {
    public enum Role: Sendable { case intent, episodeEmbedding }
    /// Ollama's name for it.
    public var id: String
    public var role: Role
    public var title: String
    public var detail: String
    public var download: String

    public static let all: [RecommendedLocalModel] = [
        RecommendedLocalModel(id: "qwen3.5:4b", role: .intent, title: "Qwen3.5 4B",
                              detail: "Reads notifications and the screen: whether to offer help, and what you will likely ask. Strong in Chinese and English.",
                              download: "3.3–4 GB"),
        RecommendedLocalModel(id: "embeddinggemma", role: .episodeEmbedding, title: "EmbeddingGemma",
                              detail: "Finds earlier cases like a new one, across Chinese and English.",
                              download: "about 620 MB"),
    ]
}
