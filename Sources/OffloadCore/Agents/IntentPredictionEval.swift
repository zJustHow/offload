import Foundation

/// Replays the decision log in time order: each request the user sent about a notification or a screen is predicted
/// by `IntentRetriever` from the cases answered before it only, and compared with what they sent. The language model's
/// prediction for the same case, kept in the log, is the baseline. Beside the replay, `live` counts how often the tasks
/// actually shown, the model's and earlier cases', were sent unchanged.
public enum IntentPredictionEval {
    public struct Report: Sendable {
        public var cases = 0, notifications = 0, screens = 0
        /// Cases whose context has a vector (the rest are matched on sender, app and words only).
        public var embedded = 0
        /// Cases with at least one candidate.
        public var answered = 0
        /// The first candidate is the request sent (`exact`: the same text, ignoring case, spaces and punctuation;
        /// `close`: `closeAt` alike); `close3`: one of the first three is.
        public var exact1 = 0, close1 = 0, close3 = 0
        /// Cases where the retriever was `confident`, and how many of those its first candidate was close.
        public var confident = 0, confidentRight = 0
        /// Cases with a language-model prediction, those sent unchanged, and those close to what was sent.
        public var modelCases = 0, modelKept = 0, modelClose = 0
        /// The weights that ranked the replay: "hand-set", or "learned" with the day they were trained.
        public var ranking = "hand-set"
        /// What happened to the tasks actually put in the input, by who wrote them: shown (answered) and sent unchanged.
        public var live: [(predictor: TaskPredictor, shown: Int, kept: Int)] = []
        /// Milliseconds per prediction (the query's embedding, the scan and the ranking).
        public var millis: [Double] = []
        /// The newest cases, when asked for.
        public var samples: [Sample] = []

        /// Share of the cases whose first suggestion was close to what was sent.
        public var rightFirst: Double { cases == 0 ? 0 : Double(close1) / Double(cases) }
        public var medianMillis: Double { millis.isEmpty ? 0 : millis.sorted()[(millis.count - 1) / 2] }
    }

    /// The same log replayed with two embedders, both with the hand-set weights (learned ones are tied to an embedder).
    public struct Comparison: Sendable {
        public var current: Report
        public var candidate: Report
    }

    public static func compare(store: KnowledgeStore, current: Embedder, candidate: Embedder) async throws -> Comparison {
        Comparison(current: try await run(store: store, embedder: current, ranking: .handSet),
                   candidate: try await run(store: store, embedder: candidate, ranking: .handSet))
    }

    public struct Sample: Sendable {
        public var origin: String
        public var sent: String
        public var suggested: [String]
        public var confident: Bool
        public var model: String?
    }

    struct Case {
        var id: String, date: Date, origin: String, app: String, sender: String, context: String
        var sent: String, predicted: String?, kept: Bool?, embedded: Bool
        /// Who wrote `predicted`; nil for rows from before the column, when only the model predicted.
        var predictor: TaskPredictor?
        /// The stored vector of the context, or an empty one.
        var space: String, vector: [Float]
    }

    /// Two requests are the same request worded differently at this `IntentRetriever.similarity`.
    public static let closeAt = 0.6

    /// Embeds what is missing, then replays every case (only `origin`'s, when given). Keeps the newest `samples` cases.
    public static func run(store: KnowledgeStore, embedder: Embedder, origin: String? = nil, config: IntentRetriever.Config = .init(),
                           ranking: IntentRetriever.Ranking = .stored, samples: Int = 0) async throws -> Report {
        try await store.syncAllEpisodeVectors(embedder: embedder)
        let retriever = IntentRetriever(store: store, embedder: embedder, config: config)
        retriever.presets = []          // the user's own requests only: presets are not what is measured here
        retriever.ranking = ranking
        let cases = try store.replayCases(origin: origin, embedder: embedder.name)
        var report = Report()
        if let ranker = retriever.ranker() {
            report.ranking = "learned (trained \(ranker.trainedAt.formatted(date: .abbreviated, time: .omitted)))"
        }
        report.live = try store.taskKeptByPredictor()
        for (index, c) in cases.enumerated() {
            let query = IntentRetriever.Query(
                origin: c.origin, app: c.app, sender: c.sender, context: c.context,
                words: c.origin == "notification" ? EpisodeContext.words(c.context) : "", now: c.date, exclude: [c.id])
            let start = ContinuousClock.now
            let prediction = try await retriever.predict(query, sync: false)
            let took = ContinuousClock.now - start
            report.millis.append(Double(took.components.seconds) * 1_000 + Double(took.components.attoseconds) / 1e15)

            report.cases += 1
            if c.origin == "screen" { report.screens += 1 } else { report.notifications += 1 }
            if c.embedded { report.embedded += 1 }
            let suggested = prediction.candidates.map(\.task)
            if let first = suggested.first {
                report.answered += 1
                if normalized(first) == normalized(c.sent) { report.exact1 += 1 }
                let close = IntentRetriever.similarity(first, c.sent) >= closeAt
                if close { report.close1 += 1 }
                if suggested.prefix(3).contains(where: { IntentRetriever.similarity($0, c.sent) >= closeAt }) { report.close3 += 1 }
                if prediction.confident { report.confident += 1; if close { report.confidentRight += 1 } }
            }
            if let predicted = c.predicted, !predicted.isEmpty, c.predictor ?? .model == .model {
                report.modelCases += 1
                if c.kept == true { report.modelKept += 1 }
                if IntentRetriever.similarity(predicted, c.sent) >= closeAt { report.modelClose += 1 }
            }
            if index >= cases.count - samples {
                report.samples.append(Sample(origin: c.origin, sent: c.sent, suggested: Array(suggested.prefix(3)),
                                             confident: prediction.confident, model: c.predicted))
            }
        }
        return report
    }

    static func normalized(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

    public static func format(_ r: Report) -> String {
        guard r.cases > 0 else {
            return "No requests to replay yet: a case is a notification or double tap whose offer you took, with what you then sent."
        }
        func pct(_ n: Int, of d: Int) -> String { d == 0 ? "—" : String(format: "%.0f%%", 100 * Double(n) / Double(d)) }
        let sorted = r.millis.sorted()
        func percentile(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * p)] }
        var lines = [
            "weights        : \(r.ranking)",
            "cases          : \(r.cases) (notifications \(r.notifications), screens \(r.screens)); with a vector \(r.embedded)",
            "answered       : \(r.answered) (\(pct(r.answered, of: r.cases))) had an earlier case like them",
            "first is right : \(pct(r.close1, of: r.cases)) close, \(pct(r.exact1, of: r.cases)) word for word",
            "right in top 3 : \(pct(r.close3, of: r.cases))",
            "confident      : \(r.confident) (\(pct(r.confident, of: r.cases))), right \(pct(r.confidentRight, of: r.confident)) of them; these could skip the model",
        ]
        lines.append(r.modelCases == 0
            ? "language model : no predictions logged for these cases"
            : "language model : \(r.modelCases) predictions, sent unchanged \(pct(r.modelKept, of: r.modelCases)), close \(pct(r.modelClose, of: r.modelCases))")
        lines.append(String(format: "time per case  : p50 %.1f ms, p95 %.1f ms", percentile(0.5), percentile(0.95)))
        for l in r.live {
            let who = l.predictor == .model ? "language model" : "earlier cases"
            lines.append("shown, from \(who): \(l.shown) answered, sent unchanged \(pct(l.kept, of: l.shown))")
        }
        lines.append("(close: the same request worded differently, \(Int(closeAt * 100))% of character pairs shared)")
        return lines.joined(separator: "\n")
    }
}

extension IntentPredictionEval {
    /// A bundled log for comparing embedders while the user's own is too short: notifications from Slack, WeChat, Mail
    /// and Messages, one a day, and what was asked about them. The same requests come in English and in Chinese from
    /// different people, so only an embedder with one space for both languages links them; some are declined, and two
    /// are asked only once.
    static let syntheticLog: [(from: String, app: String, text: String, outcome: EpisodeOutcome, asked: String?)] = {
        let slack = "com.tinyspeck.slackmacgap", wechat = "com.tencent.xinWeChat", mail = "com.apple.mail", sms = "com.apple.MobileSMS"
        let slides = "send them the slides", move = "回复说可以改时间", build = "summarize the build log", lunch = "reply that I'm in"
        return [
            ("Alice", slack, "Can you send me the slides from the planning meeting?", .accepted, slides),
            ("张伟", wechat, "明天下午的会能不能改个时间？", .accepted, move),
            ("Deals Daily", mail, "50% off all shoes this weekend only", .dismissed, nil),
            ("CI", slack, "Build failed on main: 3 tests failing in PaymentsTests", .accepted, build),
            ("李娜", wechat, "能把昨天会上的PPT发我一下吗？", .accepted, slides),
            ("Bob", slack, "Could we move tomorrow's meeting to another time?", .accepted, move),
            ("顺丰速运", wechat, "您的快递已签收，感谢使用顺丰", .dismissed, nil),
            ("Tom", sms, "Lunch today? Thinking ramen", .accepted, lunch),
            ("京东", wechat, "双十一大促，全场五折起", .dismissed, nil),
            ("CI", slack, "Build failed on release branch: lint errors", .accepted, build),
            ("王芳", wechat, "中午一起吃饭吗？楼下新开了一家", .accepted, lunch),
            ("Erin", slack, "Do you have the deck from the all-hands? Need it for my notes", .accepted, slides),
            ("陈晨", wechat, "周三的电话会议能推到下午吗", .accepted, move),
            ("Flash Sale", mail, "Flash sale: jackets 40% off today", .expired, nil),
            ("Grace", slack, "Hey, could I get a copy of the slides you presented?", .accepted, slides),
            ("Henry", slack, "Can we push our 1:1 to later this week?", .accepted, move),
            ("Sara", sms, "Lunch on Thursday? New Thai place opened", .accepted, lunch),
            ("CI", slack, "Build failed on main: timeout in IntegrationTests", .accepted, build),
            ("赵磊", wechat, "上次分享的那份幻灯片能再发我一份吗", .accepted, slides),
            ("UPS", mail, "Your package is out for delivery", .expired, nil),
            ("Ivy", slack, "Is it possible to reschedule our call?", .accepted, move),
            ("周杰", wechat, "晚上一起吃个饭？", .accepted, lunch),
            ("Mom", sms, "Did you book the flight home yet?", .accepted, "check flights home"),
            ("Jack", slack, "What's the status of the Q4 roadmap doc?", .accepted, "find the latest Q4 roadmap doc"),
            ("CI", slack, "构建失败：main 分支有 2 个测试没通过", .accepted, build),
            ("Kate", slack, "Could you forward me the presentation from Monday?", .accepted, slides),
            ("吴敏", wechat, "下午的会改到明天可以吗？", .accepted, move),
            ("拼多多", wechat, "限时秒杀，最低一元", .dismissed, nil),
        ]
    }()

    /// A store in memory holding `syntheticLog`, its last notification a day before `now`.
    public static func syntheticStore(now: Date = Date()) throws -> KnowledgeStore {
        let store = try KnowledgeStore(db: Database.inMemory())
        let log = syntheticLog
        for (i, row) in log.enumerated() {
            let event = NotificationEvent(date: now.addingTimeInterval(-Double(log.count - i) * 86_400), app: row.app, title: row.from, body: row.text)
            let id = "notification:" + event.id
            try store.recordEpisode(Episode(id: id, createdAt: event.date, origin: "notification", app: row.app, sender: try store.senderKey(row.from),
                                            proposed: "offer: reply", verdict: "intervene", intent: row.asked == nil ? "none" : "reply",
                                            context: KnowledgeStore.notificationContext(event)), titleAndBody: (row.from, row.text))
            try store.resolveEpisode(id: id, outcome: row.outcome, at: event.date.addingTimeInterval(60), action: row.asked)
        }
        return store
    }
}

extension KnowledgeStore {
    /// Requests the user sent about a notification or screen whose context is still kept, oldest first.
    func replayCases(origin: String?, embedder: String) throws -> [IntentPredictionEval.Case] {
        try db.query(
            """
            SELECT e.id, e.created_at, e.origin, e.app, e.sender, e.context, e.action, e.predicted, e.task_kept,
                   COALESCE(v.space, '') != '', e.predictor, COALESCE(v.space, ''), v.vec
            FROM episodes e LEFT JOIN episode_vec v ON v.episode_id = e.id AND v.embedder = ?
            WHERE e.origin IN ('notification', 'screen') AND e.outcome IN ('accepted', 'selfTask')
              AND COALESCE(e.action, '') != '' AND e.context IS NOT NULL AND (? IS NULL OR e.origin = ?)
            ORDER BY e.created_at
            """, [.text(embedder), .opt(origin), .opt(origin)]
        ) { r in
            IntentPredictionEval.Case(
                id: r.text(0), date: Clock.date(r.double(1)), origin: r.text(2), app: r.text(3), sender: r.text(4), context: r.text(5),
                sent: r.text(6), predicted: r.optText(7), kept: r.optInt(8).map { $0 != 0 }, embedded: r.int(9) != 0,
                predictor: r.optText(10).flatMap(TaskPredictor.init(rawValue:)), space: r.text(11),
                vector: r.isNull(12) ? [] : r.blob(12).asFloats)
        }
    }
}
