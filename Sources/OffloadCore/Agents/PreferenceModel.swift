import Foundation

/// How likely the user is to want the assistant to act on something, and how much that rests on.
public struct PreferenceEstimate: Sendable, Equatable {
    /// How specific the evidence behind the estimate is. `prior` means none: the number is a default.
    public enum Level: Int, Sendable, Comparable, CustomStringConvertible {
        case prior, origin, app, sender, kind
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
        public var description: String {
            switch self { case .prior: return "no history"; case .origin: return "this kind of source"; case .app: return "this app"; case .sender: return "this sender"; case .kind: return "this sender and topic" }
        }
    }
    /// The estimated chance the user wants the assistant to act, 0...1.
    public var probability: Double
    /// Weighted number of past cases at the most specific level that has any.
    public var evidence: Double
    public var level: Level

    public var summary: String {
        if level == .prior { return String(format: "no history yet, assuming %.0f%%", probability * 100) }
        return String(format: "%.0f%% likely wanted, from %.1f past cases about %@", probability * 100, evidence, level.description)
    }
}

/// What the user's past answers say about the next case: a Beta estimate at four levels of detail
/// (source, app, sender, sender + topic), each one shrunk toward the level above it, so a sender seen
/// twice borrows from its app while one seen forty times speaks for itself. Old cases fade (a
/// half-life, so a changed habit takes over), and answers count by how much they can be trusted
/// (see `weights`). It is plain arithmetic: it updates the moment an answer is logged, can be
/// explained, and costs nothing per notification. The language model judges what a notification says;
/// this judges how much interrupting for it is worth.
public struct PreferenceModel: Sendable {
    struct Tally { var positive = 0.0; var negative = 0.0; var total: Double { positive + negative } }

    /// How much one outcome counts for (positive) and against (negative) acting.
    public static func weights(for outcome: EpisodeOutcome) -> (positive: Double, negative: Double) {
        switch outcome {
        case .selfTask: return (1.5, 0)       // the user asked unprompted: the strongest yes
        case .accepted, .edited, .handledManually: return (1, 0)
        case .dismissed: return (0, 1)
        case .expiredSeen: return (0, 0.5)    // saw it, left it: probably no, but not sure
        case .nothing: return (0, 0.25)       // a notification that led to nothing: weak no
        case .pending, .expiredUnseen, .superseded: return (0, 0)
        }
    }

    public let priorMean: Double
    public let priorStrength: Double
    private var origins: [String: Tally] = [:]
    private var apps: [String: Tally] = [:]
    private var senders: [String: Tally] = [:]
    private var kinds: [String: Tally] = [:]

    private static func key(_ parts: String...) -> String { parts.joined(separator: "\u{1F}") }

    public init(
        episodes: [Episode], now: Date = Date(), priorMean: Double = 0.35, priorStrength: Double = 3,
        halfLife: TimeInterval = 60 * 86_400
    ) {
        self.priorMean = priorMean; self.priorStrength = priorStrength
        for e in episodes {
            let w = Self.weights(for: e.outcome)
            guard w.positive + w.negative > 0 else { continue }
            let age = max(0, now.timeIntervalSince(e.outcomeAt ?? e.createdAt))
            let fade = pow(0.5, age / halfLife)
            func add(_ t: inout Tally) { t.positive += w.positive * fade; t.negative += w.negative * fade }
            add(&origins[e.origin, default: Tally()])
            add(&apps[Self.key(e.origin, e.app), default: Tally()])
            if !e.sender.isEmpty { add(&senders[Self.key(e.origin, e.app, e.sender), default: Tally()]) }
            if !e.kind.isEmpty { add(&kinds[Self.key(e.origin, e.app, e.sender, e.kind), default: Tally()]) }
        }
    }

    public func estimate(origin: String = "notification", app: String, sender: String = "", kind: String = "") -> PreferenceEstimate {
        var mean = priorMean, evidence = 0.0, level = PreferenceEstimate.Level.prior
        func step(_ tally: Tally?, _ at: PreferenceEstimate.Level) {
            guard let tally, tally.total > 0 else { return }
            mean = (tally.positive + priorStrength * mean) / (tally.total + priorStrength)
            evidence = tally.total; level = at
        }
        step(origins[origin], .origin)
        step(apps[Self.key(origin, app)], .app)
        if !sender.isEmpty { step(senders[Self.key(origin, app, sender)], .sender) }
        if !kind.isEmpty { step(kinds[Self.key(origin, app, sender, kind)], .kind) }
        return PreferenceEstimate(probability: mean, evidence: evidence, level: level)
    }
}

extension KnowledgeStore {
    /// The model as of now, from the last year of answers.
    public func preferenceModel(now: Date = Date()) throws -> PreferenceModel {
        PreferenceModel(episodes: try episodes(since: now.addingTimeInterval(-365 * 86_400)), now: now)
    }
}
