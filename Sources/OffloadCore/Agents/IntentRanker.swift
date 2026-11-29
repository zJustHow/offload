import Foundation

/// Weights for `IntentRetriever`'s features learned from the user's own log: the probability that an earlier case's
/// request is the one the user will send now. Logistic regression (like `PersonalIntentModel`) on pairs from a
/// time-ordered replay: each request the user sent about a notification or screen, against the cases answered before it,
/// labelled by whether that case's request was the same one (`IntentRetriever.similarity` at least `sameRequest`).
public struct LearnedRanker: Sendable, Codable, Equatable {
    /// The features, in the order of `weights`.
    public static let featureNames = ["cosine", "no vector", "shared words", "same sender", "same app", "age"]
    public var weights: [Double]
    public var bias: Double
    /// The embedder whose vectors it was trained on; another embedder's cosines mean something else.
    public var embedder: String
    public var trainedAt: Date
    /// Requests replayed, pairs learned from, and pairs whose request was the same one.
    public var cases: Int, pairs: Int, matches: Int
    /// The newest requests replayed with the hand-set weights and with weights trained without them.
    public var check: Check
    /// Whether `IntentRetriever` uses it, and why (`IntentRanker.train` decides).
    public var active: Bool
    public var reason: String

    public struct Check: Sendable, Codable, Equatable {
        public var heldOut = 0
        /// Times the first suggestion was the request sent.
        public var handRight = 0, learnedRight = 0
        public var handConfident = 0, learnedConfident = 0
        public var handConfidentWrong = 0, learnedConfidentWrong = 0
    }

    /// Age enters as log(1 + days) scaled to 1 at 180 days, the retriever's window.
    static func vector(_ f: IntentRetriever.Features) -> [Double] {
        [f.cosine ?? 0, f.cosine == nil ? 1 : 0, f.words, f.sameSender ? 1 : 0, f.sameApp ? 1 : 0, log1p(f.ageDays) / log1p(180)]
    }

    func probability(_ f: IntentRetriever.Features) -> Double { Self.probability(Self.vector(f), weights, bias) }

    static func probability(_ x: [Double], _ w: [Double], _ b: Double) -> Double {
        let z = b + zip(w, x).reduce(0) { $0 + $1.0 * $1.1 }
        return 1 / (1 + exp(-max(-30, min(30, z))))
    }

    /// SGD with L2 on the weights (not the bias), starting from the smoothed base rate. Unweighted, so the result stays a
    /// probability that thresholds can be set on. Examples are visited in the given order: the same log, the same weights.
    static func fit(_ examples: [(x: [Double], y: Bool)], epochs: Int = 60, rate: Double = 0.1, l2: Double = 0.001) -> (weights: [Double], bias: Double) {
        let dim = featureNames.count
        var w = [Double](repeating: 0, count: dim)
        let positives = examples.filter(\.y).count
        let base = (Double(positives) + 1) / (Double(examples.count) + 2)
        var b = log(base / (1 - base))
        guard !examples.isEmpty else { return (w, b) }
        for epoch in 0..<epochs {
            let step = rate / (1 + 0.05 * Double(epoch))
            for e in examples {
                let error = (e.y ? 1.0 : 0.0) - probability(e.x, w, b)
                for i in 0..<dim { w[i] += step * (error * e.x[i] - l2 * w[i]) }
                b += step * error
            }
        }
        return (w, b)
    }
}

/// Learns `LearnedRanker` weights from the log and decides whether the retriever uses them: only with enough requests
/// to learn from, and only if, trained on the older requests, they do at least as well as the hand-set weights on the
/// newest ones (as often right first, and no more often confidently wrong). Run nightly and by `offload episodes learn`.
public enum IntentRanker {
    /// Requests needed before anything is learned, and pairs whose request was the same one.
    public static let minCases = 40, minMatches = 20
    /// The newest share of the requests, held out to check the learned weights.
    public static let heldOutShare = 0.3
    /// Earlier cases with a request paired with each request, newest first.
    static let pairsPerCase = 200

    /// Trains, checks, stores and returns the result, active or not.
    @discardableResult
    public static func train(store: KnowledgeStore, embedder: Embedder, config: IntentRetriever.Config = .init(), now: Date = Date()) async throws -> LearnedRanker {
        try await store.syncAllEpisodeVectors(embedder: embedder)
        let retriever = IntentRetriever(store: store, embedder: embedder, config: config)
        let cases = try store.replayCases(origin: nil, embedder: embedder.name)
        var ranker = LearnedRanker(weights: Array(repeating: 0, count: LearnedRanker.featureNames.count), bias: 0, embedder: embedder.name,
                                   trainedAt: now, cases: cases.count, pairs: 0, matches: 0, check: .init(), active: false, reason: "")
        guard cases.count >= minCases else {
            ranker.reason = "\(cases.count) requests to learn from; it needs \(minCases)"
            try store.setLearnedRanker(ranker)
            return ranker
        }
        let salt = try store.episodeSalt()
        func query(_ c: IntentPredictionEval.Case) -> (IntentRetriever.Query, EmbeddedVector?) {
            (IntentRetriever.Query(origin: c.origin, app: c.app, sender: c.sender, context: c.context,
                                   words: c.origin == "notification" ? EpisodeContext.words(c.context) : "", now: c.date, exclude: [c.id]),
             c.vector.isEmpty ? nil : EmbeddedVector(space: c.space, values: c.vector))
        }
        func examples(_ c: IntentPredictionEval.Case, _ q: IntentRetriever.Query, _ v: EmbeddedVector?,
                      _ inputs: (rows: [IntentRetriever.Row], hashes: [String], references: [String: [Float]])) -> [(x: [Double], y: Bool)] {
            retriever.features(q, query: v, hashes: inputs.hashes, rows: inputs.rows, references: inputs.references)
                .filter { !$0.row.declined }
                .prefix(pairsPerCase)
                .map { (LearnedRanker.vector($0.features), IntentRetriever.similarity($0.row.request ?? "", c.sent) >= config.sameRequest) }
        }

        // The older requests teach; the newest check what they taught. Rows are fetched once per request.
        let split = Int((Double(cases.count) * (1 - heldOutShare)).rounded())
        var older: [(x: [Double], y: Bool)] = [], newer: [(x: [Double], y: Bool)] = []
        for c in cases.prefix(split) {
            let (q, v) = query(c)
            older += examples(c, q, v, try await retriever.inputs(q))
        }
        let trial = LearnedRanker.fit(older)
        var candidate = ranker
        (candidate.weights, candidate.bias) = trial
        for c in cases.dropFirst(split) {
            let (q, v) = query(c)
            let inputs = try await retriever.inputs(q)
            newer += examples(c, q, v, inputs)
            let hand = retriever.rank(q, query: v, hashes: inputs.hashes, rows: inputs.rows, references: inputs.references, ranker: nil)
            let learned = retriever.rank(q, query: v, hashes: inputs.hashes, rows: inputs.rows, references: inputs.references, ranker: candidate)
            func right(_ p: IntentRetriever.Prediction) -> Bool {
                p.best.map { IntentRetriever.similarity($0.task, c.sent) >= IntentPredictionEval.closeAt } ?? false
            }
            ranker.check.heldOut += 1
            if right(hand) { ranker.check.handRight += 1 }
            if right(learned) { ranker.check.learnedRight += 1 }
            if hand.confident { ranker.check.handConfident += 1; if !right(hand) { ranker.check.handConfidentWrong += 1 } }
            if learned.confident { ranker.check.learnedConfident += 1; if !right(learned) { ranker.check.learnedConfidentWrong += 1 } }
        }
        let all = older + newer
        ranker.pairs = all.count
        ranker.matches = all.filter(\.y).count
        let k = ranker.check
        let summary = "on the newest \(k.heldOut) requests it was right first \(k.learnedRight) times (hand-set weights: \(k.handRight)), "
            + "confidently wrong \(k.learnedConfidentWrong) times (hand-set: \(k.handConfidentWrong))"
        if ranker.matches < minMatches {
            (ranker.weights, ranker.bias) = trial
            ranker.reason = "only \(ranker.matches) earlier requests were the same as a later one; it needs \(minMatches)"
        } else if k.learnedRight < k.handRight || k.learnedConfidentWrong > k.handConfidentWrong {
            (ranker.weights, ranker.bias) = trial
            ranker.reason = "not used: " + summary
        } else {
            // Checked; now learned from every request.
            (ranker.weights, ranker.bias) = LearnedRanker.fit(all)
            ranker.active = true
            ranker.reason = "used: " + summary
        }
        try store.setLearnedRanker(ranker)
        return ranker
    }
}

extension KnowledgeStore {
    static let rankerKey = "retrieval.ranker"

    /// The last result of `IntentRanker.train`, active or not.
    public func learnedRanker() throws -> LearnedRanker? {
        guard let json = try metaString(Self.rankerKey) else { return nil }
        return try? JSONDecoder().decode(LearnedRanker.self, from: Data(json.utf8))
    }

    func setLearnedRanker(_ ranker: LearnedRanker) throws {
        try setMetaString(Self.rankerKey, String(decoding: try JSONEncoder().encode(ranker), as: UTF8.self))
    }
}
