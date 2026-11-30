import Foundation

/// Errors raised by `LanguageModel` backends.
public enum LLMError: Error, CustomStringConvertible, Sendable {
    case unavailable(String)
    case badResponse(String)
    case http(status: Int, body: String)
    case unparseable(String)
    case cancelled
    /// A backend that runs its own loop stopped at the turn limit it was given (`DelegatedTask.maxTurns`).
    case turnLimit

    public var description: String {
        switch self {
        case .unavailable(let m): return "model unavailable: \(m)"
        case .badResponse(let m): return "bad model response: \(m)"
        case .http(let s, let b): return "HTTP \(s): \(b.prefix(300))"
        case .unparseable(let m): return "could not parse model output: \(m)"
        case .cancelled: return "cancelled"
        case .turnLimit: return "the model reached its turn limit"
        }
    }
}

extension LLMError {
    /// Whether `error` means the model could not be reached or is not there (a local server not running, a model not
    /// downloaded), rather than that it answered badly: what falling back to another model, or starting Ollama, is for.
    public static func isUnreachable(_ error: Error) -> Bool {
        if let e = error as? LLMError, case .http(let status, _) = e { return [404, 502, 503].contains(status) }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorNetworkConnectionLost,
                NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut].contains(ns.code)
    }
}
