import Foundation
import OffloadCore

extension Commands {
    /// `offload notify`: what the assistant would do with one notification, logged in the decision log
    /// without showing anything. This is shadow mode: the log of what it would have done, set against
    /// what you then do, is what it learns from.
    static func notify(_ a: Args) async throws {
        guard let app = a.flags["app"], let from = a.flags["from"] else {
            fail("usage: notify --app <bundle-id> --from <sender> [--thread T] [--dry] <text>   (or the text on stdin)")
        }
        var body = a.positional.joined(separator: " ")
        if body.isEmpty, isatty(0) == 0 { body = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }
        let rt = try Runtime()
        let event = NotificationEvent(app: app, title: from, body: body.trimmingCharacters(in: .whitespacesAndNewlines), thread: a.flags["thread"] ?? "")
        let decider = NotificationDecider(store: rt.store, memory: rt.memory, model: rt.assistantModel)
        let dry = a.has("dry")
        let decision = dry ? try await decider.decide(event) : try await decider.shadow(event)
        guard let d = decision else { out("Already logged."); return }
        out("action      : \(d.action.rawValue)\(d.kind.isEmpty ? "" : " (\(d.kind))")")
        out("urgency     : \(d.urgency), confidence \(d.confidence.rawValue)")
        out("decided by  : \(d.decidedBy)")
        if !d.why.isEmpty { out("why         : \(d.why)") }
        out("your history: \(d.preference.summary)")
        out(dry ? "(dry run: nothing was logged)" : "Logged. Nothing was shown.")
    }

    /// `offload notifications`: the system notification centre as a source for `notify`, in shadow mode.
    /// Reading it needs Full Disk Access for whatever runs this (the terminal, or Offload.app).
    static func notifications(_ a: Args) async throws {
        let sub = a.positional.first ?? "status"
        let reader = a.flags["db"].map { NotificationCenterReader(databaseURL: URL(fileURLWithPath: $0)) } ?? NotificationCenterReader()
        let rt = try Runtime()

        func explain(_ error: Error) -> String {
            if case ConnectorError.permissionDenied = error {
                return """
                    macOS will not let this program read the notification database.
                    Give it Full Disk Access (System Settings > Privacy & Security > Full Disk Access): add the
                    terminal you run `offload` from, or Offload.app, then quit and reopen it and try again.
                    (\(error))
                    """
            }
            return "\(error)"
        }
        let messages: IMessageSentReader = a.flags["messages-db"].map { IMessageSentReader(databaseURL: URL(fileURLWithPath: $0)) } ?? IMessageSentReader()
        /// `lease`: a long-running watcher holds the watch, so a second one (the app's) stands aside instead of deciding everything twice.
        func watcher(lease: Bool = false) -> NotificationWatcher {
            NotificationWatcher(
                reader: reader, store: rt.store, decider: NotificationDecider(store: rt.store, memory: rt.memory, model: rt.assistantModel),
                replies: a.has("no-replies") ? nil : messages, owner: lease ? "terminal:\(ProcessInfo.processInfo.processIdentifier)" : nil)
        }
        func show(_ report: NotificationWatcher.Report, dry: Bool) {
            if report.started {
                out("Starting point set: notifications from now on will be looked at. Earlier ones are not read (use --backfill HOURS to include some).")
                return
            }
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            for h in report.handled {
                let e = h.notification.event, d = h.decision
                out("\(f.string(from: e.date))  \(e.app)  \(String(e.title.prefix(28)))  ->  \(d.action.rawValue)\(d.kind.isEmpty ? "" : " (\(d.kind))")  [\(d.decidedBy)]")
            }
            var notes: [String] = []
            if report.alreadyLogged > 0 { notes.append("\(report.alreadyLogged) already logged") }
            if report.skippedIgnored > 0 { notes.append("\(report.skippedIgnored) from ignored apps") }
            if report.skippedEmpty > 0 { notes.append("\(report.skippedEmpty) with no text") }
            if report.skippedOld > 0 { notes.append("\(report.skippedOld) too old") }
            if report.repliesFound > 0 { notes.append("\(report.repliesFound) you answered yourself") }
            if report.unreadable > 0 { notes.append("\(report.unreadable) could not be decoded (run `offload notifications probe`)") }
            if !notes.isEmpty { out("(" + notes.joined(separator: ", ") + ")") }
            if let problem = report.replyProblem { err("could not check your replies in Messages (they count as unanswered until then): \(problem)") }
            for failure in report.failures.prefix(3) { err("could not decide: \(failure)") }
            if report.more { out("(more are waiting; run again)") }
            if dry { out("(dry run: nothing was logged)") }
        }

        switch sub {
        case "status":
            out("database : \(reader.databaseURL.path)")
            do {
                let seen = try rt.store.notificationsSeen()
                let m = try reader.read(excluding: seen ?? [], limit: 0)
                out("access   : ok, \(m.total) notifications in the notification centre")
                out("position : \(seen == nil ? "not started (run `offload notifications poll`)" : "\(m.waiting) new since the last poll")")
            } catch { out("access   : no\n" + explain(error).split(separator: "\n").map { "           " + $0 }.joined(separator: "\n")) }
            do {
                _ = try messages.sent(since: Date().addingTimeInterval(-60))
                out("replies  : your own replies in Messages can be seen (text is never read)")
            } catch { out("replies  : cannot see your replies in Messages: \(error)") }
            if let who = try rt.store.notificationWatcher() { out("watching : \(who) is reading notifications now") }
            let ignored = try rt.store.notificationIgnoredApps()
            out("ignored  : \(ignored.isEmpty ? "none" : ignored.sorted().joined(separator: ", ")) (Offload's own notifications are always skipped)")
            let logged = try rt.store.episodes(origin: "notification")
            let counts = Dictionary(grouping: logged, by: \.outcome).mapValues(\.count)
            out("logged   : \(logged.count) notifications" + (logged.isEmpty ? "" : " (" + EpisodeOutcome.allCases.compactMap { o in counts[o].map { "\(o.rawValue) \($0)" } }.joined(separator: ", ") + ")"))

        case "probe":
            do {
                let p = try reader.probe()
                out("rows: \(p.rows); of the newest \(p.sampled), \(p.decoded) decode")
                if let first = p.firstRow, let last = p.lastRow { out("row numbers: \(first) to \(last)\(Int64(p.rows) < last - first + 1 ? " (gaps: the system deletes cleared notifications)" : "")") }
                let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
                func ago(_ d: Date?) -> String {
                    guard let d else { return "none" }
                    let m = Int(Date().timeIntervalSince(d) / 60)
                    return "\(f.string(from: d)) (\(m < 120 ? "\(m) min ago" : "\(m / 60) h ago"))"
                }
                out("newest delivered, from its payload: \(ago(p.newestPayloadDate))")
                out("newest delivered, from its column : \(ago(p.newestColumnDate))")
                out("tables:")
                for (name, columns) in p.tables.sorted(by: { $0.key < $1.key }) { out("  \(name)(\(columns.joined(separator: ", ")))") }
                out("payload shapes (names and types only):")
                for s in p.shapes { out("  \(s)") }
                out("apps in the newest rows (use `offload notifications ignore <app>` to skip one):")
                for c in p.apps.prefix(15) { out("  \(String(c.count).padding(toLength: 4, withPad: " ", startingAt: 0)) \(c.app)") }
                if p.sampled > 0, p.decoded < p.sampled { out("Some rows do not decode: this reader does not match this macOS version's format.") }
            } catch { fail(explain(error)) }

        case "replies":
            // Can notifications be tied to the conversations you write in? Prints only what identifiers look like, never what they are.
            let hours = a.flags["hours"].flatMap(Double.init) ?? 24
            do {
                let all = try reader.read(limit: 500).items.map(\.event).filter { Date().timeIntervalSince($0.date) <= hours * 3_600 }
                let check = try ReplyCheck.run(all, source: messages)
                let items = check.items
                out("Messages notifications in the last \(Int(hours)) h: \(items.count)")
                let tied = items.filter { !$0.via.isEmpty }
                out("  tied to a conversation in your Messages: \(tied.count)")
                for way in ["thread", "person", "title"] { out("    through the \(way): \(items.filter { $0.via.contains(way) }.count)") }
                let answered = items.compactMap(\.repliedAfter)
                let earlier = items.filter { ($0.latestWrite ?? 0) < 0 }.count
                if earlier > 0 { out("  you had last written in that conversation before the notification arrived: \(earlier)") }
                out("  you wrote back within 6 h: \(answered.count)\(answered.isEmpty ? "" : " (after " + answered.map { "\(Int($0 / 60)) min" }.joined(separator: ", ") + ")")")
                let loose = items.filter { $0.via.isEmpty }
                if !loose.isEmpty {
                    out("  not tied, and what their identifiers look like (letters a, digits 9):")
                    for i in loose.prefix(5) {
                        out("    thread \"\(ConversationIdentity.shape(i.thread))\"  people [\(i.people.map { "\"" + ConversationIdentity.shape($0) + "\"" }.joined(separator: ", "))]  title \"\(ConversationIdentity.shape(i.title))\"")
                    }
                    out("  the conversations in your Messages look like (distinct shapes):")
                    var shown = Set<String>()
                    for c in check.conversations {
                        let line = c.map { "\"" + ConversationIdentity.shape($0) + "\"" }.joined(separator: "  ")
                        if shown.insert(line).inserted, shown.count <= 6 { out("    " + line) }
                    }
                }
            } catch { fail(explain(error)) }

        case "poll":
            let dry = a.has("dry")
            let backfill = a.flags["backfill"].flatMap(Double.init).map { $0 * 3_600 }
            do {
                show(try await watcher().poll(limit: a.flags["limit"].flatMap(Int.init) ?? 50, backfill: backfill, dry: dry), dry: dry)
            } catch { fail(explain(error)) }

        case "watch":
            let interval = max(2, a.flags["interval"].flatMap(Double.init) ?? 10)
            let backfill = a.flags["backfill"].flatMap(Double.init).map { $0 * 3_600 }
            let w = watcher(lease: true)
            out("Watching the notification centre every \(Int(interval))s. Nothing is shown; decisions are logged. Ctrl-C to stop.")
            // Give the watch back on Ctrl-C, so the app can take it at once instead of after the lease runs out.
            signal(SIGINT, SIG_IGN)
            let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
            interrupt.setEventHandler { w.release(); exit(0) }
            interrupt.resume()
            var started = false, toldHeld = false
            while true {
                do {
                    let report = try await w.poll(backfill: backfill, skipIfUnchanged: true)
                    if let other = report.heldBy {
                        if !started {
                            fail("""
                                Offload is already reading notifications (\(other)). Only one at a time: turn off "Learn from the notifications I get" in Offload's settings, \
                                or stop the other `offload notifications watch`, then try again.
                                """)
                        }
                        if !toldHeld { err("\(other) has taken over reading notifications; waiting for it to stop."); toldHeld = true }
                    } else {
                        toldHeld = false
                        show(report, dry: false)
                    }
                    started = true
                } catch {
                    if !started { fail(explain(error)) }
                    err("poll failed, will retry: \(error)")
                }
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }

        case "ignore", "unignore":
            guard a.positional.count > 1 else { fail("usage: notifications \(sub) <bundle-id>...") }
            var apps = try rt.store.notificationIgnoredApps()
            for id in a.positional.dropFirst() { if sub == "ignore" { apps.insert(id) } else { apps.remove(id) } }
            try rt.store.setNotificationIgnored(apps)
            out("ignored: \(apps.isEmpty ? "none" : apps.sorted().joined(separator: ", "))")

        default: fail("usage: notifications [--db FILE] [status | probe | replies | poll [--dry] [--backfill HOURS] [--limit N] | watch [--interval S] [--backfill HOURS] | ignore <app>... | unignore <app>...]")
        }
    }

    /// `offload episodes`: the decision log, and what the assistant has concluded from it so far.
    static func episodes(_ a: Args) throws {
        let rt = try Runtime()
        switch a.positional.first ?? "stats" {
        case "stats":
            let all = try rt.store.episodes()
            if all.isEmpty { out("Nothing logged yet. Suggestions and `offload notify` add to it."); return }
            let model = try rt.store.preferenceModel()
            for (origin, list) in Dictionary(grouping: all, by: \.origin).sorted(by: { $0.key < $1.key }) {
                out("\(origin): \(list.count)")
                let counts = Dictionary(grouping: list, by: \.outcome).mapValues(\.count)
                for outcome in EpisodeOutcome.allCases { if let n = counts[outcome] { out("  \(outcome.rawValue.padding(toLength: 16, withPad: " ", startingAt: 0)) \(n)") } }
                for app in Set(list.map(\.app)).sorted() { out("  \(app): \(model.estimate(origin: origin, app: app).summary)") }
                out()
            }
        case "list":
            let limit = a.flags["limit"].flatMap(Int.init) ?? 20
            let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"
            for e in try rt.store.episodes(limit: limit) {
                let score = e.score.map { String(format: " p=%.2f", $0) } ?? ""
                out("\(f.string(from: e.createdAt))  \(e.origin.padding(toLength: 12, withPad: " ", startingAt: 0)) \(e.outcome.rawValue.padding(toLength: 15, withPad: " ", startingAt: 0)) \(e.app)\(e.kind.isEmpty ? "" : " [\(e.kind)]")  \(e.proposed ?? "")\(score)")
            }
        default: fail("usage: episodes [stats | list [--limit N]]")
        }
    }
}
