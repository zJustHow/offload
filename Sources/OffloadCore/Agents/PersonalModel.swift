import Foundation

/// On-device estimate of how likely the user is to accept an offer of help with a notification.
///
/// Logistic regression over binary features: salted word hashes already stored in the decision log (so no text is
/// needed), the sender, and the app. Trained only on explicit `accepted`/`dismissed` answers; ignored offers are not
/// examples. Training is cheap and is redone on each request, so the model always reflects the current log.
///
/// It does not understand content (the language model does); it only knows how the user answered similar
/// notifications. Nothing should rely on it until `isReady`.
public struct PersonalIntentModel: Sendable {
    public struct Example: Sendable, Equatable {
        public var features: [String]
        public var accepted: Bool
        public init(features: [String], accepted: Bool) { self.features = features; self.accepted = accepted }
    }

    /// Minimum total answers, and minimum per class, before `isReady`.
    public static let minExamples = 20
    public static let minPerClass = 3

    public private(set) var weights: [String: Double] = [:]
    public private(set) var bias = 0.0
    public private(set) var accepted = 0
    public private(set) var dismissed = 0
    public var examples: Int { accepted + dismissed }
    public var isReady: Bool { examples >= Self.minExamples && min(accepted, dismissed) >= Self.minPerClass }

    public init() {}

    /// Returns the estimated probability (0–1) that an offer for a notification with these features is accepted.
    public func probability(_ features: [String]) -> Double {
        var z = bias
        for f in Set(features) { z += weights[f] ?? 0 }
        return 1 / (1 + exp(-max(-30, min(30, z))))
    }

    /// Trains with SGD and L2 regularization. Pass `examples` in a fixed order so the same log yields the same model.
    public static func train(_ examples: [Example], epochs: Int = 60, rate: Double = 0.2, l2: Double = 0.02) -> PersonalIntentModel {
        var m = PersonalIntentModel()
        m.accepted = examples.filter(\.accepted).count
        m.dismissed = examples.count - m.accepted
        // Initialize the bias to the Laplace-smoothed base rate rather than 50%.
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

    // MARK: - Evaluation

    /// Cross-validated performance compared with always predicting the training base rate.
    public struct Evaluation: Sendable, Equatable {
        public var examples: Int
        public var folds: Int
        public var accuracy: Double
        public var baselineAccuracy: Double
        public var logLoss: Double
        public var baselineLogLoss: Double
        /// Whether the model beats the baseline on both accuracy and log loss; required before it may decide.
        public var beatsBaseline: Bool { accuracy > baselineAccuracy && logLoss < baselineLogLoss }
    }

    /// Runs stratified k-fold cross-validation with a fixed-seed shuffle, so results are repeatable and independent of
    /// log order (every k-th row would align with periodic patterns such as rotating senders). Returns nil if there
    /// are fewer than `folds * 2` examples.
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

/// Deterministic SplitMix64 generator, so evaluation is repeatable.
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

/// Thresholds for letting the personal model decide. By default (see `notificationLearned`) it only records a score
/// beside each decision for calibration; when enabled, it decides confident cases and leaves the rest to the
/// language model.
public struct PersonalPolicy: Sendable {
    /// Probability at or above which help is offered without consulting the language model.
    public var offerAbove = 0.75
    /// Probability at or below which help is skipped, except for the `exploreRate` share.
    public var skipBelow = 0.10
    /// Fraction of would-be skips offered anyway: skipped offers produce no answer, so without exploration the model
    /// could never correct a wrong skip.
    public var exploreRate = 0.10
    public var random: @Sendable () -> Double = { Double.random(in: 0..<1) }
    public init() {}
}

extension KnowledgeStore {
    // MARK: - Training data

    /// Returns the feature list: word hashes as stored in the log, `S:<sender>`, and `A:<app>`.
    func personalFeatures(sender: String, app: String, terms: String) -> [String] {
        terms.split(separator: " ").map(String.init) + (sender.isEmpty ? [] : ["S:" + sender]) + ["A:" + app]
    }

    /// Returns features for a notification not yet in the log, built the same way.
    func personalFeatures(for event: NotificationEvent) throws -> [String] {
        personalFeatures(sender: try senderKey(event.title), app: event.app, terms: try notificationTerms(title: event.title, body: event.body))
    }

    /// Returns notification episodes with an explicit `accepted`/`dismissed` outcome, oldest first. Pending, expired,
    /// and other outcomes are not answers to an offer.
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

    // MARK: - Scores and decision setting

    /// Stores the personal model's score on an episode.
    func setScore(id: String, _ score: Double) throws {
        try db.run("UPDATE episodes SET score = ? WHERE id = ?", [.double(score), .text(id)])
    }

    /// Whether the personal model may decide confident cases. Off by default.
    public func notificationLearned() throws -> Bool { try metaString("notifications.learned") == "1" }
    public func setNotificationLearned(_ on: Bool) throws { try setMetaString("notifications.learned", on ? "1" : "0") }

    /// Returns, per equal-width score band, the number of answered offers and how many were accepted. A calibrated
    /// model shows higher acceptance in higher bands.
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
