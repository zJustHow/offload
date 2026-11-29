import Foundation
import SwiftUI

/// The notch assistant's state machine. It knows nothing about models or agents: the app wires its
/// callbacks, and reports progress by calling the methods below. Everything is on the main actor
/// so SwiftUI can observe it directly.
@MainActor
public final class NotchModel: ObservableObject {
    public enum Phase: Equatable, Sendable, CaseIterable { case hidden, input, thinking, working, confirm, question, answer, error, prompt }
    public enum DraftAction: Sendable { case copy, insert }

    /// What the user is being asked to approve. `irreversible` is the original "this cannot be undone"
    /// question; `needsApproval` is a tool that asks every time (a connected app, the web, a note edit);
    /// `plan` is the assistant's plan, shown as a list, to be approved once before it acts.
    public struct Approval: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case irreversible, needsApproval, plan }
        public var kind: Kind
        public var title: String
        public var detail: String
        /// Why it is being asked, in words (empty for the original irreversible question).
        public var reason: String
        public init(kind: Kind, title: String = "Needs your OK", detail: String, reason: String = "") {
            self.kind = kind; self.title = title; self.detail = detail; self.reason = reason
        }
    }

    /// Something the assistant noticed by itself and offers to help with. The user answers it, ignores it, or lets it lapse.
    public struct Prompt: Equatable, Sendable, Identifiable {
        public var id: String
        /// Who it is from.
        public var title: String
        /// What it says: shown while the prompt is up, and kept nowhere.
        public var detail: String
        /// Where it came from (an app's name).
        public var source: String
        /// What the assistant is asked if the user accepts: put in the input for them to change before sending.
        public var task: String
        /// Prompts with the same group are about the same thing (one person's burst of messages) and become one.
        public var group: String
        public init(id: String, title: String, detail: String, source: String, task: String, group: String) {
            self.id = id; self.title = title; self.detail = detail; self.source = source; self.task = task; self.group = group
        }
    }
    /// How a prompt ended. A prompt that was pushed aside before the user could answer it has no outcome.
    public enum PromptOutcome: Sendable { case accepted, dismissed, expired }

    /// One line of the assistant's own checklist for a task with several steps.
    public struct ChecklistItem: Equatable, Sendable {
        public enum State: Equatable, Sendable { case pending, active, done }
        public var text: String
        public var state: State
        public init(_ text: String, _ state: State) { self.text = text; self.state = state }
    }

    /// One thing the assistant did while working, as shown in the notch: opening an app, searching, clicking.
    public struct Step: Equatable, Sendable, Identifiable {
        public enum State: Equatable, Sendable { case running, done, failed }
        public var id: Int
        public var title: String
        /// An SF Symbol for the kind of step.
        public var symbol: String
        public var state: State
        /// How many times in a row it was done: looking at the screen three times is one step, "×3".
        public var count: Int
        public init(id: Int, title: String, symbol: String, state: State, count: Int = 1) {
            self.id = id; self.title = title; self.symbol = symbol; self.state = state; self.count = count
        }
    }

    @Published public private(set) var phase: Phase = .hidden
    @Published public var input = ""
    @Published public private(set) var status = ""
    /// The task's steps so far, oldest first (the last few of them).
    @Published public private(set) var activity: [Step] = []
    /// The steps' titles.
    public var steps: [String] { activity.map(\.title) }
    @Published public private(set) var answer = ""
    /// True when `answer` is a drafted reply (offered with Copy and Insert) rather than an answer.
    @Published public private(set) var isDraft = false
    /// True after the draft was copied, so the button can say so.
    @Published public private(set) var copied = false
    @Published public private(set) var sources: [String] = []
    @Published public private(set) var confirmation: String?
    @Published public private(set) var approval: Approval?
    @Published public private(set) var checklist: [ChecklistItem] = []
    @Published public private(set) var question = ""
    @Published public private(set) var options: [String] = []
    /// The text the user is typing as an answer to `question`.
    @Published public var answerInput = ""
    @Published public private(set) var errorText = ""
    /// The prompt on screen, in the `prompt` phase.
    @Published public private(set) var prompt: Prompt?

    /// Called with what the user typed. The app decides what it asks for (an answer, a draft, an action).
    public var onSubmit: ((String) -> Void)?
    /// Called with the draft's text when the user copies it or asks for it to be inserted.
    public var onDraftAction: ((DraftAction, String) -> Void)?
    public var onStop: (() -> Void)?
    public var onDismiss: (() -> Void)?
    /// Called when a prompt that was shown to the user ends, with how.
    public var onPromptEnd: ((Prompt, PromptOutcome) -> Void)?
    /// How long a prompt stays up before it lapses.
    public var promptDuration: TimeInterval = 45
    /// How long to wait before the next queued prompt once the surface is free, so the last one has finished retracting.
    public var promptGap: TimeInterval = 0.7
    public nonisolated static let maxQueuedPrompts = 5
    private var promptQueue: [Prompt] = []
    private var promptTimer: Task<Void, Never>?

    private var confirmContinuation: CheckedContinuation<Bool, Never>?
    private var answerContinuation: CheckedContinuation<String?, Never>?
    public static let maxSteps = 6
    /// Earlier steps drawn under the current one.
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

    /// Sends the current text. Ignored when a task is already running, and when the text is empty.
    public func submit() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phase == .input, !text.isEmpty else { return }
        input = ""
        status = "Thinking…"
        activity = []; checklist = []
        set(.thinking)
        onSubmit?(text)
    }

    /// Opens the surface on work the app started itself (a double tap): it shows the steps as they come, with Stop,
    /// exactly as a request the user sent. Returns false, and changes nothing, when the surface is busy with something
    /// else (the user typing, a task running, a question waiting).
    @discardableResult
    public func beginWork(status: String) -> Bool {
        guard takeOver() else { return false }
        resetOutput()
        input = ""
        self.status = status
        set(.thinking)
        return true
    }

    /// Ends work the app started by opening the input with `text` in it, for the user to change, send or close.
    public func finishWork(input text: String = "") {
        guard isShowingWork else { return }
        resetOutput()
        input = text
        set(.input)
    }

    /// Whether the surface is showing work in progress (`beginWork`, or a request the user sent).
    public var isShowingWork: Bool { phase == .thinking || phase == .working }

    /// Whether the surface may be opened on something new: not while the user is typing, a task is running or a
    /// question waits. A prompt gives way (the user's own request comes first; the prompt is not answered).
    private func takeOver() -> Bool {
        if phase == .prompt { endPrompt(nil) }
        return phase == .hidden || phase == .answer || phase == .error
    }

    public func addStep(_ text: String) { beginStep(text) }

    /// The assistant started a step. Whatever it was doing before is over (it does one thing at a time), and
    /// doing the same thing again right after is the same step, counted. While it waits on an approval or a
    /// question the step is kept but the surface stays on what the user is being asked.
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

    /// The step in progress is over: done, or it did not work.
    public func endStep(failed: Bool = false) {
        guard isWorking, let i = activity.firstIndex(where: { $0.state == .running }) else { return }
        activity[i].state = failed ? .failed : .done
    }

    /// The step being done now, if there is one; between steps the assistant is thinking.
    public var currentStep: Step? { activity.last.flatMap { $0.state == .running ? $0 : nil } }

    /// The steps drawn under the current one, newest first: the ones before it, or every step when none is running.
    public var trail: [Step] {
        let earlier = currentStep == nil ? activity : Array(activity.dropLast())
        return Array(earlier.suffix(Self.maxTrailRows).reversed())
    }

    private var isWorking: Bool { phase == .thinking || phase == .working || phase == .confirm || phase == .question }

    private func settleRunningSteps() {
        for i in activity.indices where activity[i].state == .running { activity[i].state = .done }
    }

    /// Asks the user to approve something irreversible. Resolves when they choose, or `false` if the
    /// surface is dismissed first — a dismissed question is never an approval.
    public func requestConfirmation(_ description: String) async -> Bool {
        await requestApproval(Approval(kind: .irreversible, detail: description))
    }

    /// The same question, in any of its kinds. A newer question replaces an unanswered one (as a "no").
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

    /// Asks the user a question while a task runs: with `options`, as buttons (and they may still type
    /// their own answer); without, as a text field. Resolves with the answer, or nil if they skip it or the
    /// surface is dismissed first.
    public func requestAnswer(question text: String, options choices: [String] = []) async -> String? {
        if let pending = answerContinuation { answerContinuation = nil; pending.resume(returning: nil) }
        return await withCheckedContinuation { cont in
            question = text
            options = Array(choices.filter { !$0.isEmpty }.prefix(Self.maxOptions))
            answerInput = ""
            answerContinuation = cont
            set(.question)
        }
    }

    /// Answers the open question with the typed text, or with a chosen option.
    public func answerQuestion(_ text: String? = nil) {
        let answer = (text ?? answerInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cont = answerContinuation, !answer.isEmpty else { return }
        finishQuestion(cont, with: answer)
    }

    public func skipQuestion() {
        guard let cont = answerContinuation else { return }
        finishQuestion(cont, with: nil)
    }

    private func finishQuestion(_ cont: CheckedContinuation<String?, Never>, with answer: String?) {
        answerContinuation = nil
        question = ""; options = []; answerInput = ""
        set(.working)
        cont.resume(returning: answer)
    }

    /// Replaces the assistant's checklist (it sends the whole list each time). Shown while it works.
    public func setChecklist(_ items: [ChecklistItem]) {
        guard phase == .thinking || phase == .working || phase == .confirm || phase == .question else { return }
        checklist = items
        if phase == .thinking { set(.working) }
    }

    /// The rows to draw: all of them when there are few, otherwise a window around the step in progress.
    public var visibleChecklist: [ChecklistItem] {
        let all = checklist
        guard all.count > Self.maxChecklistRows else { return all }
        let current = all.firstIndex { $0.state != .done } ?? all.count - 1
        let start = min(max(0, current - 1), all.count - Self.maxChecklistRows)
        return Array(all[start..<(start + Self.maxChecklistRows)])
    }

    /// A plan as separate lines: it may arrive as "1. A 2. B" on one line or as one step per line.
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

    public func finish(answer: String, sources: [String] = []) {
        show(answer, sources: sources, isDraft: false)
    }

    /// Shows a drafted reply for the user to look over, with Copy and Insert beside it. Nothing
    /// reaches a text field until the user chooses Insert.
    public func finishDraft(_ text: String, sources: [String] = []) {
        show(text, sources: sources, isDraft: true)
    }

    public func copyDraft() {
        guard phase == .answer, isDraft else { return }
        copied = true
        onDraftAction?(.copy, answer)
    }

    /// Hands the draft to the app and closes the surface, so the field underneath gets the keyboard back.
    public func insertDraft() {
        guard phase == .answer, isDraft else { return }
        let text = answer
        onDraftAction?(.insert, text)
        dismiss()
    }

    private func show(_ text: String, sources: [String], isDraft: Bool) {
        answer = text
        self.sources = sources
        self.isDraft = isDraft
        copied = false
        confirmation = nil; approval = nil; checklist = []
        if let cont = answerContinuation { answerContinuation = nil; cont.resume(returning: nil) }
        set(.answer)
    }

    public func fail(_ message: String) {
        errorText = message
        confirmation = nil; approval = nil
        if let cont = confirmContinuation { confirmContinuation = nil; cont.resume(returning: false) }
        if let cont = answerContinuation { answerContinuation = nil; cont.resume(returning: nil) }
        set(.error)
    }

    /// Whether a click outside the surface closes it: only while it waits on the user with nothing at
    /// stake (typing, reading an answer, an error). Never while working, since the assistant's own clicks
    /// on this Mac would close it, nor on an approval or a question, where a stray click must not answer.
    public var closesOnClickAway: Bool { phase == .input || phase == .answer || phase == .error }

    public func stop() {
        onStop?()
        dismiss()
    }

    public func dismiss() {
        if phase == .prompt { endPrompt(.dismissed); return }
        if let cont = confirmContinuation { confirmContinuation = nil; cont.resume(returning: false) }
        if let cont = answerContinuation { answerContinuation = nil; cont.resume(returning: nil) }
        resetOutput()
        input = ""
        phase = .hidden
        onDismiss?()
        showNextPromptSoon()
    }

    // MARK: Prompts

    /// Offers help with something. It appears when the surface is free: never over what the user is doing, and
    /// never two at once. Prompts about the same thing merge into one that shows the newest text, and only a few
    /// wait; the rest are dropped, which is not an answer.
    public func offer(_ new: Prompt) {
        if var shown = prompt, shown.group == new.group {
            shown.detail = new.detail; shown.task = new.task; prompt = shown; return
        }
        if let i = promptQueue.firstIndex(where: { $0.group == new.group }) {
            promptQueue[i].detail = new.detail; promptQueue[i].task = new.task; return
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

    /// Closes the prompt on screen. With an outcome the app is told; without one (the user went elsewhere) it is not.
    private func endPrompt(_ outcome: PromptOutcome?) {
        promptTimer?.cancel(); promptTimer = nil
        guard let ended = prompt else { return }
        set(.hidden)                                     // before telling the app, so it can open the input at once
        if let outcome { onPromptEnd?(ended, outcome) }
        showNextPromptSoon()
    }

    // MARK: internals

    private func set(_ new: Phase) {
        // Whatever takes the surface from an unanswered prompt, the prompt is over (and not answered).
        if phase == .prompt, new != .prompt { promptTimer?.cancel(); promptTimer = nil; prompt = nil }
        phase = new
    }

    private func resetOutput() {
        status = ""; activity = []; answer = ""; sources = []; confirmation = nil; approval = nil; errorText = ""; isDraft = false; copied = false
        checklist = []; question = ""; options = []; answerInput = ""
    }
}
