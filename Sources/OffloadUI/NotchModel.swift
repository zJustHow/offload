import Foundation
import SwiftUI

/// The notch assistant's state machine. It has no knowledge of models or agents: the app sets the callbacks and
/// reports progress through the methods below. Main-actor isolated so SwiftUI can observe it directly.
@MainActor
public final class NotchModel: ObservableObject {
    public enum Phase: Equatable, Sendable, CaseIterable { case hidden, input, thinking, working, confirm, question, answer, error, prompt }

    /// A request for approval. `irreversible`: cannot be undone. `needsApproval`: a tool that always asks (a connected
    /// app, the web). `plan`: the assistant's plan, approved once before it acts.
    public struct Approval: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case irreversible, needsApproval, plan }
        public var kind: Kind
        public var title: String
        public var detail: String
        /// Why approval is needed, in plain words. Empty for `irreversible`.
        public var reason: String
        public init(kind: Kind, title: String = "Needs your OK", detail: String, reason: String = "") {
            self.kind = kind; self.title = title; self.detail = detail; self.reason = reason
        }
    }

    /// An unsolicited offer of help (for example, with a notification). The user accepts, dismisses, or lets it expire.
    public struct Prompt: Equatable, Sendable, Identifiable {
        public var id: String
        /// The sender.
        public var title: String
        /// The message text. Shown while the prompt is up and not stored.
        public var detail: String
        /// The originating app's name.
        public var source: String
        /// The request placed in the input on accept, for the user to edit before sending.
        public var task: String
        /// Merge key: prompts with the same group (e.g. one person's burst of messages) collapse into one.
        public var group: String
        /// Other requests offered beside `task` once accepted.
        public var suggestions: [Suggestion]
        public init(id: String, title: String, detail: String, source: String, task: String, group: String, suggestions: [Suggestion] = []) {
            self.id = id; self.title = title; self.detail = detail; self.source = source; self.task = task; self.group = group
            self.suggestions = suggestions
        }
    }

    /// A request offered under the input: `label` is what the chip says, `input` what choosing it puts in the field
    /// (the label, or the label with context the app adds, such as the notification it is about).
    public struct Suggestion: Equatable, Sendable {
        public var label: String
        public var input: String
        public var candidateID: String?
        public init(_ label: String, input: String? = nil, candidateID: String? = nil) {
            self.label = label; self.input = input ?? label; self.candidateID = candidateID
        }
    }
    /// How a shown prompt ended. A prompt displaced before the user could answer has no outcome.
    public enum PromptOutcome: Sendable { case accepted, dismissed, expired }

    /// One item of the assistant's checklist for a multi-step task.
    public struct ChecklistItem: Equatable, Sendable {
        public enum State: Equatable, Sendable { case pending, active, done }
        public var text: String
        public var state: State
        public init(_ text: String, _ state: State) { self.text = text; self.state = state }
    }

    /// One action the assistant took (opening an app, searching, clicking).
    public struct Step: Equatable, Sendable, Identifiable {
        public enum State: Equatable, Sendable { case running, done, failed }
        public var id: Int
        public var title: String
        /// SF Symbol name for the kind of step.
        public var symbol: String
        public var state: State
        /// Consecutive repetitions; shown as "×N".
        public var count: Int
        public init(id: Int, title: String, symbol: String, state: State, count: Int = 1) {
            self.id = id; self.title = title; self.symbol = symbol; self.state = state; self.count = count
        }
    }

    @Published public private(set) var phase: Phase = .hidden
    /// The field's text. Editing it ends `refining`: the user's words are never replaced.
    @Published public var input = "" {
        didSet { if refining, input != earlyInput { refining = false; earlyInput = nil } }
    }
    /// Requests offered under the input during `input`; the one the field holds is not shown (`visibleSuggestions`).
    @Published public private(set) var suggestions: [Suggestion] = []
    /// The field holds an early suggestion that a slower, better one may still replace (`refine`), if left untouched.
    @Published public private(set) var refining = false
    private var earlyInput: String?
    public nonisolated static let maxSuggestions = 3
    @Published public private(set) var status = ""
    /// The task's most recent steps (at most `maxSteps`), oldest first.
    @Published public private(set) var activity: [Step] = []
    public var steps: [String] { activity.map(\.title) }
    @Published public private(set) var answer = ""
    @Published public private(set) var sources: [String] = []
    /// The answer is from a task that stopped at its turn limit, which Continue resumes (`continueTask`).
    @Published public private(set) var canContinue = false
    @Published public private(set) var confirmation: String?
    @Published public private(set) var approval: Approval?
    @Published public private(set) var checklist: [ChecklistItem] = []
    @Published public private(set) var question = ""
    @Published public private(set) var options: [String] = []
    /// Which of the assistant's questions is on screen (from 1), and how many it asked at once; 1 of 1 for one.
    @Published public private(set) var questionNumber = 0
    @Published public private(set) var questionCount = 0
    /// The typed answer to `question`.
    @Published public var answerInput = ""
    @Published public private(set) var errorText = ""
    /// The prompt on screen during the `prompt` phase.
    @Published public private(set) var prompt: Prompt?

    /// Called with the submitted text; the app runs the request.
    public var onSubmit: ((String) -> Void)?
    public var onSuggestionSelected: ((Suggestion) -> Void)?
    public var onStop: (() -> Void)?
    /// Called when the user has a task that stopped at its turn limit carry on; the app resumes it.
    public var onContinue: (() -> Void)?
    public var onDismiss: (() -> Void)?
    /// Called when a shown prompt ends, with its outcome.
    public var onPromptEnd: ((Prompt, PromptOutcome) -> Void)?
    /// Seconds a prompt stays up before it expires.
    public var promptDuration: TimeInterval = 45
    /// Delay before the next queued prompt, so the previous one finishes retracting.
    public var promptGap: TimeInterval = 0.7
    public nonisolated static let maxQueuedPrompts = 5
    private var promptQueue: [Prompt] = []
    private var promptTimer: Task<Void, Never>?

    private var confirmContinuation: CheckedContinuation<Bool, Never>?
    /// How the question on screen ended: answered, skipped, or ended for good (closed, stopped, failed or superseded),
    /// which ends the rest of its batch too.
    private enum Reply { case answered(String), skipped, ended }
    private var answerContinuation: CheckedContinuation<Reply, Never>?
    /// Counts batches of questions, so one that was superseded leaves the newer one's state alone.
    private var questionBatch = 0
    public static let maxSteps = 6
    /// Number of earlier steps drawn under the current one.
    public nonisolated static let maxTrailRows = 3
    private var nextStepID = 0
    public nonisolated static let maxOptions = 4
    public nonisolated static let maxChecklistRows = 5
    public nonisolated static let maxPlanLines = 8

    public init() {}

    // MARK: Lifecycle

    /// Opens the input field.
    public func present() {
        guard takeOver() else { return }
        resetOutput()
        set(.input)
    }

    /// Sends the current input. Ignored outside the `input` phase or when the trimmed text is empty.
    public func submit() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phase == .input, !text.isEmpty else { return }
        input = ""
        suggestions = []; refining = false; earlyInput = nil
        status = "Thinking…"
        activity = []; checklist = []
        set(.thinking)
        onSubmit?(text)
    }

    /// Opens the surface on work the app started itself (e.g. a double tap) and shows its steps with Stop, as for a
    /// submitted request. Returns false and changes nothing when the surface is busy (typing, a task, a question).
    @discardableResult
    public func beginWork(status: String) -> Bool {
        guard takeOver() else { return false }
        resetOutput()
        input = ""
        self.status = status
        set(.thinking)
        return true
    }

    /// Ends app-started work by opening the input prefilled with `text`, with `suggestions` under it. With `refining`,
    /// `text` is an early suggestion `refine` may replace. Ignored unless work is showing.
    public func finishWork(input text: String = "", suggestions offered: [Suggestion] = [], refining: Bool = false) {
        guard isShowingWork else { return }
        resetOutput()
        input = text
        suggestions = Self.distinct(offered)
        self.refining = refining && !text.isEmpty
        earlyInput = self.refining ? text : nil
        set(.input)
    }

    /// Replaces the early suggestion with `text` (and the suggestions with `offered`) if the field still holds it as it
    /// was put there; otherwise leaves everything as the user has it. Ends refining either way. Returns whether it replaced.
    @discardableResult
    public func refine(input text: String, suggestions offered: [Suggestion]) -> Bool {
        guard refining, phase == .input, let early = earlyInput, input == early else { endRefining(); return false }
        endRefining()
        input = text
        suggestions = Self.distinct(offered)
        return true
    }

    /// Ends refining without a change: the slower suggestion failed, agreed, or came too late.
    public func endRefining() { refining = false; earlyInput = nil }

    /// Sets the requests offered under the input (after `present` and prefilling it, as for an accepted prompt).
    public func offerSuggestions(_ offered: [Suggestion]) {
        guard phase == .input else { return }
        suggestions = Self.distinct(offered)
    }

    /// Puts a suggestion's text in the field, in place of what it held.
    public func useSuggestion(_ suggestion: Suggestion) {
        guard phase == .input else { return }
        if suggestion.candidateID != nil, !suggestions.contains(suggestion) { return }
        input = suggestion.input
        onSuggestionSelected?(suggestion)
    }

    /// The suggestions to draw: those whose text is not already in the field, at most `maxSuggestions`.
    public var visibleSuggestions: [Suggestion] {
        guard phase == .input else { return [] }
        return Array(suggestions.filter { $0.input != input }.prefix(Self.maxSuggestions))
    }

    /// Without empty labels or repeated inputs, in order; one more than `maxSuggestions` is kept, as the field holds one.
    private static func distinct(_ offered: [Suggestion]) -> [Suggestion] {
        var seen = Set<String>()
        return Array(offered.filter { !$0.label.trimmingCharacters(in: .whitespaces).isEmpty && seen.insert($0.input).inserted }.prefix(maxSuggestions + 1))
    }

    public var isShowingWork: Bool { phase == .thinking || phase == .working }

    /// Returns whether new content may take the surface. A showing prompt yields first, without an outcome.
    private func takeOver() -> Bool {
        if phase == .prompt { endPrompt(nil) }
        return phase == .hidden || phase == .answer || phase == .error
    }

    public func addStep(_ text: String) { beginStep(text) }

    /// Starts a step and shows it as the status. A still-running step is marked done first (its end event may arrive
    /// late); repeating the previous step increments its count. During `confirm` or `question` the phase is kept.
    public func beginStep(_ title: String, symbol: String = "circle.fill") {
        guard isWorking else { return }
        settleRunningSteps()
        if var last = activity.last, last.title == title, last.state == .done {
            last.state = .running; last.count += 1
            activity[activity.count - 1] = last
        } else {
            nextStepID += 1
            activity.append(Step(id: nextStepID, title: title, symbol: symbol, state: .running))
            if activity.count > Self.maxSteps { activity.removeFirst(activity.count - Self.maxSteps) }
        }
        status = title
        if phase == .thinking { set(.working) }
    }

    /// Marks the running step as done or failed.
    public func endStep(failed: Bool = false) {
        guard isWorking, let i = activity.firstIndex(where: { $0.state == .running }) else { return }
        activity[i].state = failed ? .failed : .done
    }

    /// The last step if it is running; nil between steps.
    public var currentStep: Step? { activity.last.flatMap { $0.state == .running ? $0 : nil } }

    /// Up to `maxTrailRows` finished steps, newest first. A step running again keeps its row, which shows the runs
    /// already finished while the caption shows this one, so a repeat only updates the row's count instead of taking
    /// the row back into the caption: rows only ever arrive at the top, and the trail never moves up.
    public var trail: [Step] {
        let finished = activity.compactMap { step -> Step? in
            guard step.state == .running else { return step }
            guard step.count > 1 else { return nil }
            var earlier = step
            earlier.state = .done; earlier.count -= 1   // a step is only counted again after a run that was done
            return earlier
        }
        return Array(finished.suffix(Self.maxTrailRows).reversed())
    }

    private var isWorking: Bool { phase == .thinking || phase == .working || phase == .confirm || phase == .question }

    private func settleRunningSteps() {
        for i in activity.indices where activity[i].state == .running { activity[i].state = .done }
    }

    /// Asks the user to approve an irreversible action. Returns their choice, or `false` if the surface is dismissed
    /// first: a dismissed question is never an approval.
    public func requestConfirmation(_ description: String) async -> Bool {
        await requestApproval(Approval(kind: .irreversible, detail: description))
    }

    /// Asks for approval of any kind. A pending request is resolved as `false` first.
    public func requestApproval(_ request: Approval) async -> Bool {
        if let pending = confirmContinuation { confirmContinuation = nil; pending.resume(returning: false) }
        return await withCheckedContinuation { cont in
            approval = request
            confirmation = request.detail
            confirmContinuation = cont
            set(.confirm)
        }
    }

    public func resolveConfirmation(_ allow: Bool) {
        guard let cont = confirmContinuation else { return }
        confirmContinuation = nil
        confirmation = nil
        approval = nil
        set(.working)
        cont.resume(returning: allow)
    }

    /// One of the assistant's questions, with the answers it offers (possibly none).
    public struct Question: Equatable, Sendable {
        public var text: String
        public var options: [String]
        public init(_ text: String, options: [String] = []) { self.text = text; self.options = options }
    }

    /// Asks one question with up to `maxOptions` answer buttons and a text field. Returns the answer, or nil if skipped
    /// or dismissed. A pending question is resolved as nil first.
    public func requestAnswer(question text: String, options choices: [String] = []) async -> String? {
        await requestAnswers([Question(text, options: choices)]).first ?? nil
    }

    /// Asks the questions one at a time, each with up to `maxOptions` answer buttons and a text field, numbered while
    /// there are several. Returns an answer per question, nil for one skipped. Closing the surface, stopping or an
    /// error ends the batch, leaving the rest unanswered. Pending questions are resolved as nil first.
    public func requestAnswers(_ questions: [Question]) async -> [String?] {
        if let pending = answerContinuation { answerContinuation = nil; pending.resume(returning: .ended) }
        let list = questions.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        questionBatch += 1
        let batch = questionBatch
        var answers: [String?] = []
        for (i, q) in list.enumerated() {
            let reply = await withCheckedContinuation { cont in
                question = q.text
                options = Array(q.options.filter { !$0.isEmpty }.prefix(Self.maxOptions))
                questionNumber = i + 1; questionCount = list.count
                answerInput = ""
                answerContinuation = cont
                set(.question)
            }
            switch reply {
            case .answered(let a): answers.append(a)
            case .skipped: answers.append(nil)
            case .ended:
                // Whoever ended it has already moved the surface on.
                return answers + Array(repeating: nil, count: list.count - answers.count)
            }
        }
        if batch == questionBatch, !list.isEmpty {
            question = ""; options = []; answerInput = ""; questionNumber = 0; questionCount = 0
            set(.working)
        }
        return answers
    }

    /// Answers the open question with `text` (a chosen option) or, if nil, the typed `answerInput`.
    public func answerQuestion(_ text: String? = nil) {
        let answer = (text ?? answerInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cont = answerContinuation, !answer.isEmpty else { return }
        answerContinuation = nil
        cont.resume(returning: .answered(answer))
    }

    /// Skips the open question; the next one of its batch, if any, takes its place.
    public func skipQuestion() {
        guard let cont = answerContinuation else { return }
        answerContinuation = nil
        cont.resume(returning: .skipped)
    }

    /// Replaces the checklist; the assistant sends the whole list each time. Ignored unless a task is running.
    public func setChecklist(_ items: [ChecklistItem]) {
        guard phase == .thinking || phase == .working || phase == .confirm || phase == .question else { return }
        checklist = items
        if phase == .thinking { set(.working) }
    }

    /// The checklist rows to draw: at most `maxChecklistRows`, starting just before the first unfinished item.
    public var visibleChecklist: [ChecklistItem] {
        let all = checklist
        guard all.count > Self.maxChecklistRows else { return all }
        let current = all.firstIndex { $0.state != .done } ?? all.count - 1
        let start = min(max(0, current - 1), all.count - Self.maxChecklistRows)
        return Array(all[start..<(start + Self.maxChecklistRows)])
    }

    /// Splits a plan into lines, whether it arrives one step per line or as "1. A 2. B" on one line. Strips a leading
    /// "Plan:" and caps the result at `maxPlanLines`, the last line summarizing the rest.
    public nonisolated static func planLines(from text: String) -> [String] {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.lowercased().hasPrefix("plan:") { body = String(body.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines) }
        var lines = body.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if lines.count == 1, let re = try? NSRegularExpression(pattern: #"\s+(?=\d{1,2}[.)]\s)"#) {
            let line = lines[0], range = NSRange(line.startIndex..., in: line)
            let split = re.stringByReplacingMatches(in: line, range: range, withTemplate: "\n")
            lines = split.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        guard lines.count > maxPlanLines else { return lines }
        return Array(lines.prefix(maxPlanLines - 1)) + ["… and \(lines.count - maxPlanLines + 1) more steps"]
    }

    /// Shows the task's answer. With `canContinue`, the task stopped at its turn limit and the answer offers Continue.
    public func finish(answer: String, sources: [String] = [], canContinue: Bool = false) {
        self.answer = answer
        self.sources = sources
        self.canContinue = canContinue
        confirmation = nil; approval = nil; checklist = []
        if let cont = answerContinuation { answerContinuation = nil; cont.resume(returning: .ended) }
        question = ""; options = []; answerInput = ""; questionNumber = 0; questionCount = 0
        set(.answer)
    }

    /// Resumes the task whose answer offers Continue: its steps show again, with Stop, as for a submitted request.
    public func continueTask() {
        guard phase == .answer, canContinue else { return }
        resetOutput()
        status = "Continuing…"
        set(.thinking)
        onContinue?()
    }

    public func fail(_ message: String) {
        errorText = message
        confirmation = nil; approval = nil
        if let cont = confirmContinuation { confirmContinuation = nil; cont.resume(returning: false) }
        if let cont = answerContinuation { answerContinuation = nil; cont.resume(returning: .ended) }
        set(.error)
    }

    /// Whether a click outside closes the surface. Not while working (the assistant's own clicks would close it) nor
    /// on an approval or question, where a stray click must not answer.
    public var closesOnClickAway: Bool { phase == .input || phase == .answer || phase == .error }

    public func stop() {
        onStop?()
        dismiss()
    }

    public func dismiss() {
        if phase == .prompt { endPrompt(.dismissed); return }
        if let cont = confirmContinuation { confirmContinuation = nil; cont.resume(returning: false) }
        if let cont = answerContinuation { answerContinuation = nil; cont.resume(returning: .ended) }
        resetOutput()
        input = ""
        phase = .hidden
        onDismiss?()
        showNextPromptSoon()
    }

    // MARK: Prompts

    /// Queues a prompt to show when the surface is hidden. One with the same `group` as a shown or queued prompt
    /// updates it instead (its detail, task and suggestions); beyond `maxQueuedPrompts` new prompts are dropped without
    /// an outcome.
    public func offer(_ new: Prompt) {
        if var shown = prompt, shown.group == new.group {
            shown.detail = new.detail; shown.task = new.task; shown.suggestions = new.suggestions; prompt = shown; return
        }
        if let i = promptQueue.firstIndex(where: { $0.group == new.group }) {
            promptQueue[i].detail = new.detail; promptQueue[i].task = new.task; promptQueue[i].suggestions = new.suggestions
            return
        }
        guard promptQueue.count < Self.maxQueuedPrompts else { return }
        promptQueue.append(new)
        showNextPromptIfFree()
    }

    public func acceptPrompt() { if phase == .prompt { endPrompt(.accepted) } }
    public func dismissPrompt() { if phase == .prompt { endPrompt(.dismissed) } }

    private func showNextPromptIfFree() {
        guard phase == .hidden, prompt == nil, !promptQueue.isEmpty else { return }
        prompt = promptQueue.removeFirst()
        set(.prompt)
        let seconds = promptDuration
        promptTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.01, seconds) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.endPrompt(.expired)
        }
    }

    private func showNextPromptSoon() {
        guard !promptQueue.isEmpty else { return }
        let gap = promptGap
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.0, gap) * 1_000_000_000))
            self?.showNextPromptIfFree()
        }
    }

    /// Closes the shown prompt and reports `outcome` to the app; a nil outcome (displaced) is not reported.
    private func endPrompt(_ outcome: PromptOutcome?) {
        promptTimer?.cancel(); promptTimer = nil
        guard let ended = prompt else { return }
        set(.hidden)                                     // first, so the app's callback can open the input at once
        if let outcome { onPromptEnd?(ended, outcome) }
        showNextPromptSoon()
    }

    // MARK: Internals

    private func set(_ new: Phase) {
        // Leaving the prompt phase ends the prompt without an outcome.
        if phase == .prompt, new != .prompt { promptTimer?.cancel(); promptTimer = nil; prompt = nil }
        phase = new
    }

    private func resetOutput() {
        status = ""; activity = []; answer = ""; sources = []; canContinue = false; confirmation = nil; approval = nil; errorText = ""
        checklist = []; question = ""; options = []; answerInput = ""; questionNumber = 0; questionCount = 0
        suggestions = []; refining = false; earlyInput = nil
    }
}
