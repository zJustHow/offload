import Accelerate
import Foundation
import NaturalLanguage

/// Where the task put in the input came from, as `episodes.predictor` records it.
public enum TaskPredictor: String, Sendable, CaseIterable {
    /// The language model (`IntentRecognizer`).
    case model
    /// Earlier cases (`IntentRetriever`), without the model or in its place.
    case retrieval
    /// A common request bundled with Offload (`IntentPreset`), in the model's place, before the log had anything close.
    case preset
}

/// What the user asked for when something like this came up before. Finds the answered episodes whose context resembles
/// a new notification or screen, groups the requests the user sent in them, and ranks the groups. No language model is
/// called, so it answers in milliseconds; it can only suggest what the user has said before.
///
/// After Smart Reply (Henderson et al., arXiv 1705.00652): rank the user's own past requests rather than generate one.
/// A case's features are its context vector's resemblance (centered: see `center`), the words it shares with the new
/// one (the salted `terms`, which outlive the context), whether the sender and the app are the same, and its age. With
/// hand-set weights its similarity adds them up and its weight discounts age; with weights learned from the user's log
/// (`LearnedRanker`) its similarity is the probability that its request is the one the user will send. Either way the
/// weight is raised for requests the user made unprompted or reworded.
public final class IntentRetriever: @unchecked Sendable {
    public struct Config: Sendable {
        /// Days after which a case counts half.
        public var halfLifeDays = 45.0
        /// Centered cosine below which two contexts count as unrelated. On `AppleContextualEmbedder`, centered, unrelated
        /// messages average 0.4–0.5 and related ones 0.7–0.9.
        public var denseFloor = 0.45
        public var denseWeight = 1.0, wordsWeight = 0.7, senderWeight = 0.5, appWeight = 0.15
        /// Similarity a case needs to count at all; the same app alone (`appWeight`) is not enough.
        public var minSimilarity = 0.4
        public var neighbors = 12
        /// Character-bigram Jaccard at or above which two requests are one request worded differently.
        public var sameRequest = 0.6
        /// A prediction is `confident` when its best candidate has at least `confidentShare` of the weight, at least
        /// `confidentSupport` cases behind it (one of them at least `strongSimilarity` alike), a generic wording, and
        /// less than `maxDeclineShare` of the weight was declined.
        public var confidentShare = 0.5, confidentSupport = 2, strongSimilarity = 0.6, maxDeclineShare = 0.4
        /// Similarity a candidate's best case needs to be shown to the recognizer as a past case.
        public var fewShotSimilarity = 0.5
        /// With learned weights (`LearnedRanker`) a case's similarity is the probability that its request is the one the
        /// user will send; these stand for `minSimilarity`, `strongSimilarity` and `fewShotSimilarity` then.
        public var learnedMinSimilarity = 0.1, learnedStrongSimilarity = 0.5, learnedFewShotSimilarity = 0.3
        /// Cases searched: the newest `scanLimit` within `windowDays`.
        public var windowDays = 180.0
        public var scanLimit = 2_000
        public init() {}
    }

    /// A notification or screen to predict for, read the way its episode is stored.
    public struct Query: Sendable {
        /// "notification" or "screen"; only cases of the same origin are compared.
        public var origin: String
        public var app: String
        /// `KnowledgeStore.senderKey` of the sender, or "".
        public var sender: String
        /// Redacted, as `Episode.context` holds it.
        public var context: String
        /// Text matched against the salted `terms` (a notification's sender and message), or "".
        public var words: String
        public var now: Date
        /// Episodes never returned, such as the query's own.
        public var exclude: Set<String>

        public init(origin: String, app: String, sender: String = "", context: String, words: String = "", now: Date = Date(),
                    exclude: Set<String> = []) {
            self.origin = origin; self.app = app; self.sender = sender; self.context = context; self.words = words
            self.now = now; self.exclude = exclude
        }

        public static func notification(_ e: NotificationEvent, store: KnowledgeStore, now: Date = Date()) throws -> Query {
            Query(origin: "notification", app: e.app, sender: try store.senderKey(e.title),
                  context: PIIScan.redact(KnowledgeStore.notificationContext(e)).text, words: e.title + "\n" + e.body,
                  now: now, exclude: ["notification:" + e.id])
        }

        /// `appKey` is the front app's bundle identifier, as screen episodes store it.
        public static func screen(_ visibleText: String, appKey: String, now: Date = Date()) -> Query {
            let text = visibleText.trimmingCharacters(in: .whitespacesAndNewlines)
            return Query(origin: "screen", app: appKey, context: PIIScan.redact(String(text.suffix(KnowledgeStore.contextLimit))).text, now: now)
        }
    }

    /// An earlier case counted toward the prediction.
    public struct Neighbor: Sendable, Equatable {
        public var id: String
        public var date: Date
        public var outcome: EpisodeOutcome
        public var request: String?
        public var intent: String?
        public var context: String?
        public var similarity: Double
        public var weight: Double
        var declined: Bool { outcome == .dismissed || outcome == .expired }
    }

    /// One request, as the user worded it most recently, and the cases behind it.
    public struct Candidate: Sendable, Equatable {
        public var task: String
        /// The help kind the recognizer gave most of its cases, if any.
        public var kind: NotificationIntent.Kind?
        /// Its cases' share of the weight of every case counted, declined ones included.
        public var share: Double
        public var support: Int
        /// Similarity of its closest case.
        public var similarity: Double
        /// No dates, numbers, names or quotes: it can be suggested again as it is.
        public var isGeneric: Bool
        public var episodeIDs: [String]
        /// The `IntentPreset` it comes from, if it is one rather than the user's own request.
        public var preset: String? = nil

        /// The candidate as the recognizer's answer: help of its kind, with its wording as the task and no summary.
        public var intent: NotificationIntent { NotificationIntent(worthHelping: true, kind: kind ?? .other, task: task) }
        public var predictor: TaskPredictor { preset == nil ? .retrieval : .preset }
    }

    public struct Prediction: Sendable {
        /// Best first.
        public var candidates: [Candidate]
        public var neighbors: [Neighbor]
        /// Share of the weight from cases where the user declined the help.
        public var declineShare: Double
        /// Whether the best candidate could be suggested without asking a model (see `Config`).
        public var confident: Bool
        /// The best candidate when it could stand in for a model that failed or gave no task: generic, close, and not
        /// mostly declined, though it need not have most of the weight or more than one case. Without one, the best
        /// preset, unless the user mostly declined cases like this.
        public var fallback: Candidate?
        /// Whether learned weights ranked it (similarities are then probabilities).
        public var learned = false
        /// Bundled common requests this context looks like (`IntentPreset`), best first, other than the user's own
        /// candidates; their similarity is the match's score. Never `confident`, never shown to a model as history.
        public var presets: [Candidate] = []
        public var best: Candidate? { candidates.first }
        /// What may be offered as it is, under the input: the user's generic requests, then the presets.
        public var offerable: [Candidate] { candidates.filter(\.isGeneric) + presets }
    }

    /// Which weights turn a case's features into its similarity.
    public enum Ranking: Sendable {
        /// The learned weights the store holds, if they are active and from this embedder; the hand-set ones otherwise.
        case stored
        case handSet
        case learned(LearnedRanker)
    }

    /// What is known about how an earlier case resembles the query, before it is weighed.
    struct Features: Equatable {
        /// Centered cosine of the two contexts; nil when either has no vector in the query's space.
        var cosine: Double?
        /// Shared words, 0 to 1 (six points or more is 1).
        var words: Double
        var sameSender: Bool
        var sameApp: Bool
        var ageDays: Double
    }

    struct Row {
        var id: String, date: Date, app: String, sender: String, outcome: EpisodeOutcome
        var request: String?, intent: String?, terms: String, taskKept: Bool?, context: String?
        var space: String, vector: [Float]
        var declined: Bool { outcome == .dismissed || outcome == .expired }
    }

    public let store: KnowledgeStore
    public let embedder: Embedder
    public var config: Config
    public var ranking: Ranking = .stored
    /// Common requests offered when the context looks like theirs; empty for none.
    public var presets: [IntentPreset] = IntentPreset.all
    public var presetWeights = IntentPreset.Weights()
    /// Reference means by embedder name, and the presets' sample vectors by embedder, origin and presets, shared
    /// because the double tap makes a retriever per request.
    private static let lock = NSLock()
    private static var referenceMeans: [String: [String: [Float]]] = [:]
    private static var presetVectors: [String: [String: [EmbeddedVector]]] = [:]

    public init(store: KnowledgeStore, embedder: Embedder, config: Config = Config()) {
        self.store = store; self.embedder = embedder; self.config = config
    }

    /// Ranks what the user asked in earlier cases like `q`. With `sync`, first embeds the few contexts logged since the
    /// last call. An embedder that fails (Ollama not running, say) leaves the words, sender, app and age to rank by, as
    /// for a case with no vector: a weaker prediction rather than none. Cases it missed are embedded on a later call.
    public func predict(_ q: Query, sync: Bool = true) async throws -> Prediction {
        var query: EmbeddedVector?
        do {
            if sync { try await store.syncEpisodeVectors(embedder: embedder) }
            query = try await embedder.embed([EpisodeContext.embeddable(q.context, origin: q.origin)]).first ?? nil
        } catch {
            query = nil
        }
        let inputs = try await inputs(q, embedded: query != nil)
        let prediction = rank(q, query: query, hashes: inputs.hashes, rows: inputs.rows, references: inputs.references, ranker: ranker())
        guard !presets.isEmpty else { return prediction }
        return await withPresets(prediction, q, query: query, references: inputs.references, requests: inputs.rows.compactMap(\.request))
    }

    // MARK: - Presets

    /// `prediction` with the presets `q` looks like, worded in the user's language, other than its own candidates.
    func withPresets(_ prediction: Prediction, _ q: Query, query: EmbeddedVector?, references: [String: [Float]],
                     requests: [String]) async -> Prediction {
        let matches = await presetMatches(q, query: query, references: references).filter { $0.score >= presetWeights.minScore }
        let language = IntentPreset.language(context: q.context, requests: requests)
        var out = prediction
        out.presets = matches.compactMap { m in
            guard let preset = presets.first(where: { $0.id == m.preset }) else { return nil }
            let task = preset.task(in: language)
            guard !prediction.candidates.contains(where: { Self.similarity($0.task, task) >= config.sameRequest }) else { return nil }
            return Candidate(task: task, kind: preset.kind, share: 0, support: 0, similarity: m.score, isGeneric: true, episodeIDs: [],
                             preset: preset.id)
        }
        if out.fallback == nil, prediction.declineShare < config.maxDeclineShare { out.fallback = out.presets.first }
        return out
    }

    /// Every preset for `q`'s origin, scored, best first. The query is compared with each preset's closest sample
    /// context in its space, centered on the samples and the everyday messages: what every screen or notification
    /// shares says nothing about which preset it is.
    func presetMatches(_ q: Query, query: EmbeddedVector?, references: [String: [Float]]) async -> [IntentPreset.Match] {
        let eligible = presets.filter { $0.origins.contains(q.origin) }
        var cosines: [String: Double] = [:]
        if let query, !query.values.isEmpty, let samples = await presetSamples(origin: q.origin) {
            func inSpace(_ vs: [EmbeddedVector]) -> [[Float]] { vs.filter { $0.space == query.space && $0.values.count == query.values.count }.map(\.values) }
            let all = inSpace(samples.values.flatMap { $0 })
            let center = Self.center(all, reference: references[query.space], dim: query.values.count, referenceWeight: Float(max(1, all.count)))
            let v = Self.centered(query.values, center)
            func closest(_ vs: [EmbeddedVector]?) -> Double? { inSpace(vs ?? []).map { Double(Self.dot(v, Self.centered($0, center))) }.max() }
            // Without unrelated samples in this space, nothing to measure against: resemblance does not count.
            if let unrelated = closest(samples[Self.unrelatedKey]) {
                for preset in eligible { cosines[preset.id] = closest(samples[preset.id]).map { $0 - unrelated } }
            }
        }
        return eligible.map { $0.match(context: q.context, app: q.app, cosine: cosines[$0.id], weights: presetWeights) }
            .sorted { $0.score > $1.score }
    }

    static let unrelatedKey = "(unrelated)"

    /// The presets' sample contexts for `origin`, and the unrelated ones under `unrelatedKey`, embedded once per
    /// embedder; nil when the embedder fails.
    private func presetSamples(origin: String) async -> [String: [EmbeddedVector]]? {
        let eligible = presets.filter { $0.origins.contains(origin) }
        let key = ([embedder.name, origin] + eligible.map(\.id)).joined(separator: "|")
        if let cached = Self.lock.withLock({ Self.presetVectors[key] }) { return cached }
        let groups = eligible.map { ($0.id, $0.examples) } + [(Self.unrelatedKey, IntentPreset.unrelated[origin] ?? [])]
        let texts = groups.flatMap { $0.1.map { EpisodeContext.embeddable($0, origin: origin) } }
        guard let vectors = try? await embedder.embed(texts), vectors.count == texts.count else { return nil }
        var out: [String: [EmbeddedVector]] = [:], i = 0
        for (id, examples) in groups {
            for _ in examples {
                if let v = vectors[i], !v.values.isEmpty { out[id, default: []].append(v) }
                i += 1
            }
        }
        Self.lock.withLock { Self.presetVectors[key] = out }
        return out
    }

    /// The cases `q` is compared with, its word hashes, and the reference means (only needed, and only embedded, when
    /// `q` has a vector; without them, the stored vectors alone center it).
    func inputs(_ q: Query, embedded: Bool = true) async throws -> (rows: [Row], hashes: [String], references: [String: [Float]]) {
        let references = embedded ? ((try? await references()) ?? [:]) : [:]
        let rows = try store.retrievalRows(origin: q.origin, embedder: embedder.name, since: q.now.addingTimeInterval(-config.windowDays * 86_400),
                                           before: q.now, limit: config.scanLimit)
        let hashes = q.words.isEmpty ? [] : EpisodeTerms.hashes(q.words, salt: try store.episodeSalt())
        return (rows, hashes, references)
    }

    /// The learned weights `ranking` selects, or nil for the hand-set ones.
    func ranker() -> LearnedRanker? {
        switch ranking {
        case .handSet: return nil
        case .learned(let r): return r
        case .stored: return (try? store.learnedRanker()).flatMap { $0.active && $0.embedder == embedder.name ? $0 : nil }
        }
    }

    /// The closest case behind each of the top `limit` candidates, as past cases for `IntentRecognizer`; none on error.
    public func precedents(for q: Query, limit: Int = 2) async -> [IntentPrecedent] {
        guard limit > 0, let prediction = try? await predict(q) else { return [] }
        return prediction.candidates.prefix(limit).compactMap { c -> IntentPrecedent? in
            guard c.similarity >= (prediction.learned ? config.learnedFewShotSimilarity : config.fewShotSimilarity),
                  let n = prediction.neighbors.filter({ c.episodeIDs.contains($0.id) }).max(by: { $0.similarity < $1.similarity })
            else { return nil }
            // The recognizer shows a context's opening; a screen's newest text is at its end.
            let context = q.origin == "screen" ? n.context.map { String($0.suffix(IntentRecognizer.contextChars)) } : n.context
            return IntentPrecedent(relation: .similarContext, outcome: n.outcome, offered: c.kind, request: n.request, context: context, date: n.date)
        }
    }

    // MARK: - Ranking

    /// The cases `q` can be compared with (requests the user sent, and declines; an accepted case with no words says
    /// nothing about the wording), with their features.
    func features(_ q: Query, query: EmbeddedVector?, hashes: [String], rows: [Row], references: [String: [Float]]) -> [(row: Row, features: Features)] {
        let usable = rows.filter { !q.exclude.contains($0.id) && ($0.outcome == .dismissed || $0.outcome == .expired || !($0.request ?? "").isEmpty) }
        var center: [Float]?
        var queryVector: [Float]?
        if let query, !query.values.isEmpty {
            let dim = query.values.count
            center = Self.center(usable.filter { $0.space == query.space && $0.vector.count == dim }.map(\.vector),
                                 reference: references[query.space], dim: dim)
            queryVector = Self.centered(query.values, center)
        }
        return usable.map { r in
            var cosine: Double?
            if let query, let queryVector, r.space == query.space, r.vector.count == queryVector.count {
                cosine = Double(Self.dot(queryVector, Self.centered(r.vector, center)))
            }
            let words = hashes.isEmpty || r.terms.isEmpty ? 0 : Double(min(EpisodeTerms.score(hashes: hashes, stored: r.terms), 6)) / 6
            return (r, Features(cosine: cosine, words: words, sameSender: !q.sender.isEmpty && r.sender == q.sender, sameApp: r.app == q.app,
                                ageDays: max(0, q.now.timeIntervalSince(r.date)) / 86_400))
        }
    }

    /// The hand-set similarity: the weighted sum of the features, the vector counting only above `denseFloor`.
    func handSimilarity(_ f: Features) -> Double {
        var similarity = config.wordsWeight * f.words
        if let c = f.cosine { similarity += config.denseWeight * min(1, max(0, (c - config.denseFloor) / (1 - config.denseFloor))) }
        if f.sameSender { similarity += config.senderWeight }
        if f.sameApp { similarity += config.appWeight }
        return similarity
    }

    func rank(_ q: Query, query: EmbeddedVector?, hashes: [String], rows: [Row], references: [String: [Float]],
              ranker: LearnedRanker? = nil) -> Prediction {
        let minSimilarity = ranker == nil ? config.minSimilarity : config.learnedMinSimilarity
        let strongSimilarity = ranker == nil ? config.strongSimilarity : config.learnedStrongSimilarity
        let scored = features(q, query: query, hashes: hashes, rows: rows, references: references)
            .map { r, f in (row: r, similarity: ranker?.probability(f) ?? handSimilarity(f), ageDays: f.ageDays) }
            .filter { $0.similarity >= minSimilarity }
        let neighbors = scored.sorted { $0.similarity != $1.similarity ? $0.similarity > $1.similarity : $0.row.date > $1.row.date }
            .prefix(config.neighbors)
            .map { r, similarity, age -> Neighbor in
                // Learned weights already count age.
                let decay = ranker == nil ? pow(0.5, age / config.halfLifeDays) : 1
                var factor = 1.0
                switch r.outcome {
                case .selfTask: factor = 1.2                       // asked unprompted: the strongest sign
                case .expired: factor = 0.5                        // a weak no
                case .accepted where r.taskKept == false: factor = 1.1   // reworded: the words are the user's own
                default: break
                }
                return Neighbor(id: r.id, date: r.date, outcome: r.outcome, request: r.request, intent: r.intent, context: r.context,
                                similarity: similarity, weight: similarity * decay * factor)
            }

        let total = neighbors.reduce(0) { $0 + $1.weight }
        let declined = neighbors.filter(\.declined).reduce(0) { $0 + $1.weight }
        var groups: [[Neighbor]] = []
        for n in neighbors.filter({ !$0.declined }).sorted(by: { $0.weight > $1.weight }) {
            guard let request = n.request else { continue }
            if let i = groups.firstIndex(where: { Self.similarity($0[0].request ?? "", request) >= config.sameRequest }) { groups[i].append(n) }
            else { groups.append([n]) }
        }
        let candidates = groups.map { members -> Candidate in
            let task = members.max(by: { $0.date < $1.date })?.request ?? ""
            var votes: [NotificationIntent.Kind: Double] = [:]
            for m in members { if let kind = m.intent.flatMap({ NotificationIntent.Kind(rawValue: $0) }) { votes[kind, default: 0] += m.weight } }
            return Candidate(task: task, kind: votes.max(by: { $0.value < $1.value })?.key,
                             share: total > 0 ? members.reduce(0) { $0 + $1.weight } / total : 0, support: members.count,
                             similarity: members.map(\.similarity).max() ?? 0, isGeneric: Self.isGeneric(task), episodeIDs: members.map(\.id))
        }.sorted { $0.share != $1.share ? $0.share > $1.share : $0.support > $1.support }

        let declineShare = total > 0 ? declined / total : 0
        let confident = candidates.first.map {
            $0.share >= config.confidentShare && $0.support >= config.confidentSupport && $0.similarity >= strongSimilarity
                && $0.isGeneric && declineShare < config.maxDeclineShare
        } ?? false
        let fallback = candidates.first.flatMap {
            $0.isGeneric && $0.similarity >= strongSimilarity && declineShare < config.maxDeclineShare ? $0 : nil
        }
        return Prediction(candidates: candidates, neighbors: neighbors, declineShare: declineShare, confident: confident, fallback: fallback,
                          learned: ranker != nil)
    }

    // MARK: - With the recognizer

    /// The answer for a notification or screen, and where its task came from.
    public struct Choice: Sendable {
        public var intent: NotificationIntent?
        /// Who wrote `intent.task`; nil when there is no task.
        public var predictor: TaskPredictor?
        /// Why the model gave no answer, when it was asked and failed.
        public var modelError: Error?
    }

    /// Puts `prediction` before the model. A confident prediction answers alone and the model is not asked. Otherwise
    /// the model (`recognize`, when there is one) answers; when it fails, or says help is needed without a task, the
    /// prediction's `fallback` fills in. The model's "no help needed" stands, and a cancelled request stays cancelled.
    public static func choose(_ prediction: Prediction?, recognize: (@Sendable () async throws -> NotificationIntent)?) async -> Choice {
        if let prediction, prediction.confident, let best = prediction.best {
            return Choice(intent: best.intent, predictor: .retrieval)
        }
        let fallback = prediction?.fallback
        guard let recognize else { return Choice(intent: fallback?.intent, predictor: fallback?.predictor) }
        do {
            var intent = try await recognize()
            guard intent.worthHelping else { return Choice(intent: intent) }
            if !intent.task.isEmpty { return Choice(intent: intent, predictor: .model) }
            guard let fallback else { return Choice(intent: intent) }
            intent.task = fallback.task
            return Choice(intent: intent, predictor: fallback.predictor)
        } catch {
            if error is CancellationError || Task.isCancelled { return Choice(modelError: error) }
            return Choice(intent: fallback?.intent, predictor: fallback?.predictor, modelError: error)
        }
    }

    // MARK: - Centering

    /// Short everyday messages whose mean, in each space, estimates the direction every vector shares. Mean-pooled
    /// contextual vectors all point roughly the same way (raw cosines of unrelated messages reach 0.85–0.95); removing
    /// the shared part spreads them out ("all-but-the-top", Mu & Viswanath 2018).
    static let referenceTexts = [
        "ok thanks", "see you tomorrow", "the weather is nice today", "I will be a little late", "where are you now",
        "sounds good to me", "call me when you can", "the meeting is cancelled", "you have a new message", "how are you doing",
        "好的谢谢", "明天见", "今天天气不错", "我会晚点到", "你现在在哪", "听起来不错", "方便时给我打电话", "会议取消了", "你有一条新消息", "最近怎么样",
        "ありがとう", "また明日", "少し遅れます", "今どこにいますか",
    ]

    /// Mean of the reference texts' vectors in each space, computed once per embedder.
    private func references() async throws -> [String: [Float]] {
        let name = embedder.name
        let cached = Self.lock.withLock { Self.referenceMeans[name] }
        if let cached { return cached }
        var sums: [String: (sum: [Float], n: Float)] = [:]
        for v in try await embedder.embed(Self.referenceTexts).compactMap({ $0 }) where !v.values.isEmpty {
            var entry = sums[v.space] ?? ([Float](repeating: 0, count: v.values.count), 0)
            guard entry.sum.count == v.values.count else { continue }
            vDSP_vadd(entry.sum, 1, v.values, 1, &entry.sum, 1, vDSP_Length(v.values.count))
            entry.n += 1
            sums[v.space] = entry
        }
        let means = sums.mapValues { e in e.sum.map { $0 / e.n } }
        Self.lock.withLock { Self.referenceMeans[name] = means }
        return means
    }

    /// The mean of the stored vectors and the reference mean (which counts as `referenceWeight` vectors), so a few stored
    /// cases do not center on themselves, while many remove what the user's own contexts share (an app's menus, say).
    static func center(_ vectors: [[Float]], reference: [Float]?, dim: Int, referenceWeight: Float = 20) -> [Float]? {
        var sum = [Float](repeating: 0, count: dim)
        var n: Float = 0
        for v in vectors where v.count == dim { vDSP_vadd(sum, 1, v, 1, &sum, 1, vDSP_Length(dim)); n += 1 }
        if let reference, reference.count == dim {
            var w = referenceWeight
            var scaled = [Float](repeating: 0, count: dim)
            vDSP_vsmul(reference, 1, &w, &scaled, 1, vDSP_Length(dim))
            vDSP_vadd(sum, 1, scaled, 1, &sum, 1, vDSP_Length(dim))
            n += referenceWeight
        }
        guard n > 0 else { return nil }
        var inv = 1 / n
        vDSP_vsmul(sum, 1, &inv, &sum, 1, vDSP_Length(dim))
        return sum
    }

    static func centered(_ v: [Float], _ center: [Float]?) -> [Float] {
        guard let center, center.count == v.count else { return v }
        var out = [Float](repeating: 0, count: v.count)
        vDSP_vsub(center, 1, v, 1, &out, 1, vDSP_Length(v.count))     // v - center
        return l2normalized(out)
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var r: Float = 0
        vDSP_dotpr(a, 1, b, 1, &r, vDSP_Length(min(a.count, b.count)))
        return r
    }

    // MARK: - Requests

    /// Character-bigram Jaccard of two requests, ignoring case, spaces and punctuation; works for CJK and spaced
    /// languages alike.
    static func similarity(_ a: String, _ b: String) -> Double {
        func grams(_ s: String) -> Set<String> {
            let chars = Array(s.lowercased().filter { $0.isLetter || $0.isNumber })
            guard chars.count >= 2 else { return chars.isEmpty ? [] : [String(chars)] }
            return Set((0..<(chars.count - 1)).map { String(chars[$0...$0 + 1]) })
        }
        let x = grams(a), y = grams(b)
        guard !x.isEmpty || !y.isEmpty else { return 1 }
        return Double(x.intersection(y).count) / Double(x.union(y).count)
    }

    private static let timeWords = ["今天", "明天", "后天", "昨天", "今晚", "明晚", "周一", "周二", "周三", "周四", "周五", "周六", "周日", "周末",
                                    "星期", "礼拜", "下周", "上周", "月底", "月初"]
    private static let quotes = Set("\"“”「」『』")
    /// A Chinese number with a unit of time, date, amount or count; 一 only with a unit it must count ("一号", not "一个").
    private static let chineseCount = "[二三四五六七八九十两百千万][一二三四五六七八九十]*(点|号|日|月|年|天|周|小时|分钟|分|秒|岁|块|元|个|次|位|人|楼|层|页|张|份)"
        + "|一(号|日|月|年|天|周|小时|分钟|秒|岁|块|元)"

    /// Whether `task` can be suggested again as it is: short, and without numbers, dates or times, links, phone numbers,
    /// addresses, names, quotes or redacted parts, which would belong to the case it was said about.
    static func isGeneric(_ task: String) -> Bool {
        let t = task.trimmingCharacters(in: .whitespacesAndNewlines)
        // Digits, and Chinese numerals with a unit ("三点", "两个", "五号"): `Character.isNumber` would also refuse
        // "看一下" and "一起", where 一 counts nothing.
        guard !t.isEmpty, t.count <= 60, !t.unicodeScalars.contains(where: CharacterSet.decimalDigits.contains),
              t.range(of: Self.chineseCount, options: .regularExpression) == nil, !t.contains("[REDACTED"),
              !t.contains(where: { quotes.contains($0) }), !timeWords.contains(where: { t.contains($0) })
        else { return false }
        let types: NSTextCheckingResult.CheckingType = [.date, .link, .phoneNumber, .address]
        if let detector = try? NSDataDetector(types: types.rawValue),
           detector.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil { return false }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = t
        var named = false
        tagger.enumerateTags(in: t.startIndex..<t.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, _ in
            if let tag, [NLTag.personalName, .placeName, .organizationName].contains(tag) { named = true; return false }
            return true
        }
        return !named
    }
}

extension KnowledgeStore {
    /// Answered notification or screen episodes (`origin`) created since `since` and answered by `before`, newest first,
    /// with their context vector from `embedder`, if any.
    func retrievalRows(origin: String, embedder: String, since: Date, before: Date, limit: Int) throws -> [IntentRetriever.Row] {
        try db.query(
            """
            SELECT e.id, e.created_at, e.app, e.sender, e.outcome, e.action, e.intent, e.terms, e.task_kept, e.context,
                   COALESCE(v.space, ''), v.vec
            FROM episodes e LEFT JOIN episode_vec v ON v.episode_id = e.id AND v.embedder = ?
            WHERE e.origin = ? AND e.outcome IN ('accepted', 'selfTask', 'dismissed', 'expired')
              AND e.created_at >= ? AND COALESCE(e.outcome_at, e.created_at) <= ?
            ORDER BY e.created_at DESC LIMIT ?
            """,
            [.text(embedder), .text(origin), .double(Clock.epoch(since)), .double(Clock.epoch(before)), .int(limit)]
        ) { r in
            IntentRetriever.Row(
                id: r.text(0), date: Clock.date(r.double(1)), app: r.text(2), sender: r.text(3),
                outcome: EpisodeOutcome(rawValue: r.text(4)) ?? .pending, request: r.optText(5), intent: r.optText(6), terms: r.text(7),
                taskKept: r.optInt(8).map { $0 != 0 }, context: r.optText(9), space: r.text(10),
                vector: r.isNull(11) ? [] : r.blob(11).asFloats)
        }
    }
}
