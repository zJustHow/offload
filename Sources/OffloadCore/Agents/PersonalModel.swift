import Foundation

/// A small model of what the user takes up, learned on this Mac from their own answers: given a notification, how likely
/// is it that an offer of help with it would be accepted rather than turned down?
///
/// It is a logistic regression over a handful of yes/no features: the salted hashes of the notification's words (the very
/// codes the decision log already keeps, so no text is needed, then or now), the sender, and the app. It learns from the
/// two answers the user actually gives, `accepted` and `dismissed`; nothing is read into silence. Training is a few
/// dozen passes over a few hundred rows: instant, and redone whenever it is asked for, so it is always as current as the log.
///
/// It is deliberately modest. It cannot tell what a notification means (that is the on-device language model's job); it
/// only knows what this user did about notifications that looked like this one, as far as words, sender and app go. Until
/// there are enough answers of both kinds it says so (`isReady`) and nothing relies on it.
public struct PersonalIntentModel: Sendable {
    public struct Example: Sendable, Equatable {
        public var features: [String]
        public var accepted: Bool
        public init(features: [String], accepted: Bool) { self.features = features; self.accepted = accepted }
    }

    /// How many answers it needs before it is trusted for anything, and how many of each kind.
    public static let minExamples = 20
    public static let minPerClass = 3

    public private(set) var weights: [String: Double] = [:]
    public private(set) var bias = 0.0
    public private(set) var accepted = 0
    public private(set) var dismissed = 0
    public var examples: Int { accepted + dismissed }
    public var isReady: Bool { examples >= Self.minExamples && min(accepted, dismissed) >= Self.minPerClass }

    public init() {}

    /// The chance, 0 to 1, that an offer of help with a notification with these features would be accepted.
    public func probability(_ features: [String]) -> Double {
        var z = bias
        for f in Set(features) { z += weights[f] ?? 0 }
        return 1 / (1 + exp(-max(-30, min(30, z))))
    }

    /// Trains on `examples`, which should come in a fixed order so that the same log always gives the same model.
    public static func train(_ examples: [Example], epochs: Int = 60, rate: Double = 0.2, l2: Double = 0.02) -> PersonalIntentModel {
        var m = PersonalIntentModel()
        m.accepted = examples.filter(\.accepted).count
        m.dismissed = examples.count - m.accepted
        // Start from the base rate (with a nudge toward even), so that a lopsided log does not begin at 50%.
        let base = (Double(m.accepted) + 1) / (Double(examples.count) + 2)
        m.bias = log(base / (1 - base))
        guard !examples.isEmpty else { return m }
        for epoch in 0..<epochs {
            let step = rate / (1 + 0.05 * Double(epoch))
            for example in examples {
                let error = (example.accepted ? 1.0 : 0.0) - m.probability(example.features)
                for f in Set(example.features) { m.weights[f, default: 0] += step * (error - l2 * (m.weights[f] ?? 0)) }
                m.bias += step * error
            }
        }
        return m
    }

    // MARK: Checking it

    /// How well a model trained like this does on answers it has not seen, against always guessing the usual answer.
    public struct Evaluation: Sendable, Equatable {
        public var examples: Int
        public var folds: Int
        public var accuracy: Double
        public var baselineAccuracy: Double
        public var logLoss: Double
        public var baselineLogLoss: Double
        /// Whether it beat the guess on both counts: the only reason to let it decide anything.
        public var beatsBaseline: Bool { accuracy > baselineAccuracy && logLoss < baselineLogLoss }
    }

    /// k-fold cross-validation. The folds come from a fixed shuffle, kept to the same share of accepted and dismissed in each,
    /// so the answer is repeatable and does not depend on the order of the log (taking every k-th row would line up with
    /// anything that repeats, such as the same few senders in turn). nil when there are too few answers to split.
    public static func evaluate(_ examples: [Example], folds: Int = 5) -> Evaluation? {
        guard folds >= 2, examples.count >= folds * 2 else { return nil }
        var correct = 0, baseCorrect = 0
        var loss = 0.0, baseLoss = 0.0
        func clamp(_ p: Double) -> Double { min(max(p, 1e-6), 1 - 1e-6) }
        var foldOf = [Int](repeating: 0, count: examples.count)
        var random = SplitMix64(seed: 0x9E37_79B9_7F4A_7C15)
        for label in [true, false] {
            var indices = examples.indices.filter { examples[$0].accepted == label }
            indices.shuffle(using: &random)
            for (rank, index) in indices.enumerated() { foldOf[index] = rank % folds }
        }
        for fold in 0..<folds {
            let train = examples.indices.filter { foldOf[$0] != fold }.map { examples[$0] }
            let test = examples.indices.filter { foldOf[$0] == fold }.map { examples[$0] }
            let model = Self.train(train)
            let rate = (Double(train.filter(\.accepted).count) + 1) / (Double(train.count) + 2)
            for example in test {
                let p = clamp(model.probability(example.features)), q = clamp(rate)
                if (p >= 0.5) == example.accepted { correct += 1 }
                if (q >= 0.5) == example.accepted { baseCorrect += 1 }
                loss -= log(example.accepted ? p : 1 - p)
                baseLoss -= log(example.accepted ? q : 1 - q)
            }
        }
        let n = Double(examples.count)
        return Evaluation(
            examples: examples.count, folds: folds, accuracy: Double(correct) / n, baselineAccuracy: Double(baseCorrect) / n,
            logLoss: loss / n, baselineLogLoss: baseLoss / n)
    }
}

/// A small deterministic random generator, so that the same log always gives the same check.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// How the personal model is allowed to act. By default it only scores: its estimate is written beside each decision, so that
/// it can be checked against what the user then did before it is trusted. Switched on, it decides when it is sure and
/// leaves the rest to the language model.
public struct PersonalPolicy: Sendable {
    /// At or above this chance of being accepted, help is offered without asking the language model.
    public var offerAbove = 0.75
    /// At or below this, help is not offered, except for the share in `exploreRate`.
    public var skipBelow = 0.10
    /// The share of would-be skips that are offered anyway. A skipped offer has no answer to learn from, so without
    /// these the model could never find out it was wrong.
    public var exploreRate = 0.10
    public var random: @Sendable () -> Double = { Double.random(in: 0..<1) }
    public init() {}
}

extension KnowledgeStore {
    // MARK: The answers it learns from

    /// The features of one notification: the codes for its words (as the log keeps them), the sender and the app.
    func personalFeatures(sender: String, app: String, terms: String) -> [String] {
        terms.split(separator: " ").map(String.init) + (sender.isEmpty ? [] : ["S:" + sender]) + ["A:" + app]
    }

    /// For a notification not yet in the log: the same features, made the same way.
    func personalFeatures(for event: NotificationEvent) throws -> [String] {
        personalFeatures(sender: try senderKey(event.title), app: event.app, terms: try notificationTerms(title: event.title, body: event.body))
    }

    /// Every notification whose offer was answered, accepted or dismissed, oldest first. An offer still waiting, one that
    /// lapsed, a notification taken to the assistant by hand: none of those is an answer to an offer.
    func personalExamples() throws -> [PersonalIntentModel.Example] {
        try db.query(
            """
            SELECT sender, app, terms, outcome FROM episodes
            WHERE origin = 'notification' AND outcome IN ('accepted', 'dismissed') AND terms != ''
            ORDER BY created_at, id
            """, []
        ) { PersonalIntentModel.Example(features: personalFeatures(sender: $0.text(0), app: $0.text(1), terms: $0.text(2)), accepted: $0.text(3) == "accepted") }
    }

    public func personalModel() throws -> PersonalIntentModel { .train(try personalExamples()) }

    public func personalEvaluation() throws -> PersonalIntentModel.Evaluation? { PersonalIntentModel.evaluate(try personalExamples()) }

    // MARK: Its scores, and whether it decides

    /// Writes the personal model's estimate beside the decision it was made for.
    func setScore(id: String, _ score: Double) throws {
        try db.run("UPDATE episodes SET score = ? WHERE id = ?", [.double(score), .text(id)])
    }

    /// Whether the personal model may decide when it is sure. Off until the user turns it on.
    public func notificationLearned() throws -> Bool { try metaString("notifications.learned") == "1" }
    public func setNotificationLearned(_ on: Bool) throws { try setMetaString("notifications.learned", on ? "1" : "0") }

    /// How the scores written beside decisions compare with what the user then did: for each band, how many answered
    /// offers there were and how many of them were accepted. A model worth trusting accepts more in the higher bands.
    public func personalCalibration(bands: Int = 5) throws -> [(low: Double, high: Double, answered: Int, accepted: Int)] {
        let rows = try db.query(
            "SELECT score, outcome FROM episodes WHERE origin = 'notification' AND score IS NOT NULL AND outcome IN ('accepted', 'dismissed')", []
        ) { ($0.double(0), $0.text(1) == "accepted") }
        return (0..<bands).map { band in
            let low = Double(band) / Double(bands), high = Double(band + 1) / Double(bands)
            let inBand = rows.filter { $0.0 >= low && ($0.0 < high || band == bands - 1) }
            return (low, high, inBand.count, inBand.filter(\.1).count)
        }
    }
}
