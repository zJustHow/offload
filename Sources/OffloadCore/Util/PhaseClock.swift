import Foundation

/// How long each named part of one piece of work took, for the log: "screenshot 0.3s, OCR 0.5s, model 16.0s".
/// Durations only, never what was worked on. Shared across tasks; a part measured twice adds up.
public final class PhaseClock: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [(name: String, seconds: TimeInterval)] = []

    public init() {}

    /// Runs `body` and adds the time it took to `name`, whether it returns or throws.
    public func measure<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        let start = Date()
        defer { add(name, Date().timeIntervalSince(start)) }
        return try await body()
    }

    public func add(_ name: String, _ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        if let i = parts.firstIndex(where: { $0.name == name }) { parts[i].seconds += seconds } else { parts.append((name, seconds)) }
    }

    /// Seconds spent in `name` so far; nil if it was never measured.
    public func seconds(_ name: String) -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return parts.first { $0.name == name }?.seconds
    }

    /// The parts in the order they were first measured, e.g. "screenshot 0.3s, OCR 0.5s"; empty when none were.
    public var summary: String {
        lock.lock(); defer { lock.unlock() }
        return parts.map { "\($0.name) \(String(format: "%.1fs", $0.seconds))" }.joined(separator: ", ")
    }
}
