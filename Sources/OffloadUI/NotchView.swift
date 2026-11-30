import SwiftUI

/// The notch assistant's surface. It grows out of the hardware notch's silhouette and retracts into it. Black, white
/// and gray only; the one exception is `Lumen`'s faint light on the breathing dot, the shimmering status, and the
/// caret (`GlowCaret`, drawn by AppKit outside this view).
public struct NotchView: View {
    @ObservedObject var model: NotchModel
    let geometry: NotchGeometry
    /// Fixed animation clock for still renders; nil uses the real clock and live controls.
    var fixedPhase: Double?
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public static let canvas = CGSize(width: 660, height: 520)

    public init(model: NotchModel, geometry: NotchGeometry, fixedPhase: Double? = nil) {
        self.model = model; self.geometry = geometry; self.fixedPhase = fixedPhase
    }

    private var phase: NotchModel.Phase { model.phase }
    private var planLines: [String] { Self.planLines(model) }
    private var size: CGSize { Self.surfaceSize(model: model, geometry: geometry) }

    private static func planLines(_ model: NotchModel) -> [String] {
        model.approval?.kind == .plan ? NotchModel.planLines(from: model.approval?.detail ?? "") : []
    }

    static func surfaceSize(model: NotchModel, geometry: NotchGeometry) -> CGSize {
        NotchLayout.size(
            phase: model.phase, notch: geometry.rect.size, steps: model.trail.count, answer: model.answer,
            checklist: model.visibleChecklist.count, planLines: planLines(model).count, question: model.question,
            options: model.options, input: model.input, refining: model.refining, suggestions: model.visibleSuggestions.count)
    }

    /// The clickable area in the panel (top-left origin): the surface, centered against the top edge, plus slack.
    /// Computed from the layout rather than measured, so it is correct from the first frame without a preference.
    static func interactiveRect(model: NotchModel, geometry: NotchGeometry) -> CGRect {
        guard model.phase != .hidden else { return .zero }
        let s = surfaceSize(model: model, geometry: geometry)
        return CGRect(x: (canvas.width - s.width) / 2, y: 0, width: s.width, height: s.height).insetBy(dx: -24, dy: -8)
    }
    /// 1 when the surface fades from black into glass along its bottom edge.
    private var fade: Double { NotchLayout.fadesToGlass(phase: phase) ? 1 : 0 }
    /// Horizontal content inset from the surface's straight sides.
    private var sideInset: CGFloat { NotchLayout.sideInset(phase: phase, notchHeight: geometry.height) }
    private var shape: NotchShape { let r = NotchLayout.radii(phase: phase, notchHeight: geometry.height); return NotchShape(topRadius: r.top, bottomRadius: r.bottom) }

    private var visible: Bool { phase != .hidden }
    /// A spring for opening and morphing, a bounce-free curve for closing; short eases under Reduce Motion.
    private var morph: Animation {
        if reduceMotion { return visible ? .easeInOut(duration: 0.24) : .easeOut(duration: 0.18) }
        return visible ? IntelligenceStyle.notchSpring : IntelligenceStyle.notchRetract
    }

    /// The surface is never removed: when hidden it matches the hardware notch's size and corners, so it opens out of
    /// the cutout and retracts into it instead of fading. The panel orders out after the retract
    /// (`NotchWindowController`). Without a hardware notch the shape also fades as it shrinks.
    public var body: some View {
        ZStack(alignment: .top) {
            NotchSurface(shape: shape, fade: fade, shadowOpacity: visible ? 0.55 : 0)
                .opacity(visible || geometry.hasHardwareNotch ? 1 : 0)
            ZStack(alignment: .top) {
                if visible {
                    // Laid out at the target size and clipped by the animating shape, so text does not reflow
                    // during the morph. On close the removed view keeps its last frame and dissolves in place.
                    content
                        .padding(.top, geometry.height + 8).padding(.horizontal, sideInset).padding(.bottom, 14)
                        .frame(width: size.width, height: size.height, alignment: .top)
                        .compositingGroup()
                        .transition(still(Self.dissolve))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipShape(shape)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        // Slightly smaller while hidden, so the retract reads as being drawn into the cutout.
        .scaleEffect(reduceMotion || visible || !geometry.hasHardwareNotch ? 1 : 0.94, anchor: .top)
        .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .top)
        .animation(fixedPhase != nil ? nil : morph, value: phase)
        .animation(reduceMotion ? nil : IntelligenceStyle.entrance, value: model.activity)
        .animation(reduceMotion ? nil : IntelligenceStyle.entrance, value: model.checklist)
        // The surface extends as a request wraps onto another line, and draws back as it shortens.
        .animation(reduceMotion || fixedPhase != nil ? nil : IntelligenceStyle.entrance, value: inputHeight)
        // The next question, or a newer one, takes the old one's place through a blur, and the surface fits it.
        .animation(reduceMotion || fixedPhase != nil ? nil : IntelligenceStyle.entrance, value: model.question)
        .onKeyPress(.escape) { model.dismiss(); return .handled }
        // The input's field focuses itself when it appears (`NotchTextView`); the question's is a SwiftUI field.
        .onChange(of: phase) { _, p in if p == .question && model.options.isEmpty { focused = true } }
        .onAppear { if phase == .question && model.options.isEmpty { focused = true } }
        // So does the next question of several, which keeps the phase.
        .onChange(of: model.questionNumber) { if phase == .question && model.options.isEmpty { focused = true } }
    }

    /// Content transition in and out of the notch: blur, fade and a slight top-anchored scale, timed by `morph`.
    private static let dissolve = AnyTransition.modifier(
        active: NotchDissolve(blur: 7, opacity: 0, scale: 0.97), identity: NotchDissolve(blur: 0, opacity: 1, scale: 1))

    /// Returns `t`, `.opacity` under Reduce Motion, or no transition for still renders, which capture the view on
    /// insertion while a transition would still hold it at zero opacity.
    private func still(_ t: AnyTransition) -> AnyTransition { fixedPhase != nil ? .identity : reduceMotion ? .opacity : t }
    private var contentTransition: AnyTransition { fixedPhase != nil ? .identity : reduceMotion ? .opacity : AnyTransition(.blurReplace) }   // cross-fade through a blur
    /// `contentTransition` without its scale, for content that may hold a scroll view (the answer, the question).
    /// SwiftUI scales an AppKit scroll view by giving it a frame transform, and every step of the scale moved the clip
    /// view's origin a little: measured, a long answer came in scrolled 4.5 to 6 pt, its first line cut off at the
    /// top. Translation alone, as the surface morphs, leaves it at 0.
    private var scrollingContentTransition: AnyTransition { fixedPhase != nil ? .identity : reduceMotion ? .opacity : Self.blurFade }
    private static let blurFade = AnyTransition.modifier(
        active: NotchDissolve(blur: 7, opacity: 0, scale: 1), identity: NotchDissolve(blur: 0, opacity: 1, scale: 1))

    // MARK: - Content per phase

    @ViewBuilder private var content: some View {
        switch phase {
        case .hidden: EmptyView()
        case .input: inputRow.transition(contentTransition)
        case .thinking: thinking.transition(contentTransition)
        case .working: working.transition(contentTransition)
        case .confirm: confirm.transition(contentTransition)
        case .question: questionView.transition(scrollingContentTransition)
        case .answer: answer.transition(scrollingContentTransition)
        case .error: error.transition(contentTransition)
        case .prompt: promptView.transition(contentTransition)
        }
    }

    /// A Spotlight-style field: text sits directly on the surface (a box would cut across the glass fade), with the
    /// send arrow as a bare trailing glyph. There are no modes; the assistant decides from the text what to do. Other
    /// requests the app suggests sit under it as chips; a breathing dot says a better suggestion may still replace the
    /// one in the field.
    private var inputRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            field
            let chips = model.visibleSuggestions
            if !chips.isEmpty {
                HStack(spacing: 6) {
                    ForEach(Array(chips.enumerated()), id: \.offset) { _, suggestion in
                        Button(suggestion.label) { model.useSuggestion(suggestion) }
                            .buttonStyle(NotchChip())
                            .accessibilityLabel("Suggested request: \(suggestion.label)")
                    }
                }
                .padding(.leading, 6)
                .transition(contentTransition)
            }
        }
    }

    /// Height of the field's text, which grows a line at a time as the request wraps (`NotchLayout.inputTextHeight`).
    private var inputHeight: CGFloat {
        phase == .input ? NotchLayout.inputTextHeight(model.input, notch: geometry.rect.size, refining: model.refining) : 0
    }

    /// The field wraps a long request onto further lines, up to `NotchLayout.maxInputLines`, and the surface extends
    /// downward to fit; past that it scrolls, fading the lines out of view (`NotchInputField`). Return sends and
    /// Option-Return starts a new line. The field has the exact width and height the layout measures. The dot and
    /// send button each sit in a frame one line tall (the button overhangs it), so the row lines them up with the
    /// field's last line and is exactly as tall as the field, which stays centered in it.
    private var field: some View {
        let placeholder = Self.placeholder
        let canSend = !model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let width = NotchLayout.inputFieldWidth(notch: geometry.rect.size, refining: model.refining)
        return HStack(alignment: .bottom, spacing: NotchLayout.inputSpacing) {
            Group {
                if fixedPhase != nil {
                    // `ImageRenderer` cannot draw AppKit views, so stills use static text, inset like the field's so
                    // it wraps at the same place, and scrolled to the end as the field is while typing.
                    let scrolls = NotchLayout.inputScrolls(model.input, notch: geometry.rect.size, refining: model.refining)
                    let fade = NotchInputScrollView.fadeHeight / inputHeight
                    Text(model.input.isEmpty ? placeholder : model.input).font(.system(size: NotchLayout.inputFontSize))
                        .padding(.horizontal, 2).fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(model.input.isEmpty ? Theme.tertiary : Theme.text)
                        .frame(width: width, height: inputHeight, alignment: .bottomLeading).clipped()
                        .mask(LinearGradient(stops: [.init(color: scrolls ? .clear : .black, location: 0), .init(color: .black, location: fade)],
                                             startPoint: .top, endPoint: .bottom))
                } else {
                    NotchInputField(text: $model.input, placeholder: placeholder, onSubmit: { model.submit() })
                }
            }
            .frame(width: width, height: inputHeight, alignment: .leading)
            // The field takes its new height at once while the surface extends around it: an AppKit field shorter
            // than its text mid-animation would scroll the text to keep the caret in view.
            .transaction { $0.animation = nil }
            if model.refining {
                ThinkingDot(size: NotchLayout.refiningDot, phase: fixedPhase).accessibilityLabel("A better suggestion may still come")
                    .frame(height: NotchLayout.inputLineHeight)
            }
            Button { model.submit() } label: { Image(systemName: "arrow.up") }
                .buttonStyle(NotchGlyphButton())
                .disabled(!canSend)
                .accessibilityLabel("Send")
                .frame(height: NotchLayout.inputLineHeight)
        }
        .padding(.leading, NotchLayout.inputLeading).padding(.trailing, NotchLayout.inputTrailing)
        .frame(height: NotchLayout.inputRowHeight + inputHeight - NotchLayout.inputLineHeight)
    }

    /// Returns the last path component, truncated in the middle to `limit` characters so source capsules and the
    /// buttons fit on one row.
    static func shortName(_ source: String, limit: Int = 20) -> String {
        let name = source.split(separator: "/").last.map(String.init) ?? source
        guard name.count > limit else { return name }
        let head = (limit - 1) / 2 + (limit - 1) % 2, tail = (limit - 1) / 2
        return String(name.prefix(head)) + "…" + String(name.suffix(tail))
    }

    static let placeholder = "Ask, reply or get something done…"

    private var thinking: some View {
        HStack(spacing: 12) {
            ThinkingDot(size: 11, phase: fixedPhase)
            ShimmerText(model.status, phase: fixedPhase)
            Spacer()
            stopButton
        }
    }

    /// The current step as a shimmering caption ("Thinking…" between steps), with earlier steps trailing underneath,
    /// newest first and progressively fainter, then the checklist.
    private var working: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 12) {
                ThinkingDot(size: 11, phase: fixedPhase)
                let caption = model.currentStep.map(Self.caption) ?? "Thinking…"
                ShimmerText(caption, phase: fixedPhase).lineLimit(1)
                    .id(caption)                       // a new caption replaces the old through a blur
                    .transition(contentTransition)
                    .accessibilityLabel(model.currentStep.map { "Now: \(Self.caption($0))" } ?? "Thinking")
                Spacer(minLength: 8)
                stopButton
            }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : IntelligenceStyle.entrance, value: model.currentStep?.id)
            let trail = model.trail
            ForEach(Array(trail.enumerated()), id: \.element.id) { i, step in
                stepRow(step, age: i)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            checklistRows
        }
    }

    /// Returns the step's title, with "×N" when repeated.
    static func caption(_ step: NotchModel.Step) -> String { step.count > 1 ? "\(step.title) ×\(step.count)" : step.title }

    /// Returns a trail row's opacity; `age` 0 (the most recent) is the most opaque, with a floor of 0.3.
    static func trailOpacity(age: Int) -> Double { max(0.3, 0.62 - 0.14 * Double(age)) }

    private func stepRow(_ step: NotchModel.Step, age: Int) -> some View {
        let opacity = Self.trailOpacity(age: age)
        // Symbol width and spacing match the dot's, so symbols align under it and titles under the caption.
        return HStack(spacing: 12) {
            Image(systemName: step.state == .failed ? "exclamationmark.circle" : step.symbol)
                .font(.system(size: 10, weight: .medium)).frame(width: 11)
            Text(step.title).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
            if step.count > 1 {
                Text("×\(step.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.white.opacity(opacity * 0.7))
            }
            if step.state == .failed {
                Text("didn't work").font(.system(size: 11)).foregroundStyle(.white.opacity(opacity * 0.8))
            }
        }
        .foregroundStyle(.white.opacity(opacity))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(step))
    }

    static func spoken(_ step: NotchModel.Step) -> String {
        var words = step.title
        if step.count > 1 { words += ", \(step.count) times" }
        switch step.state { case .running: words += ", in progress"; case .done: words += ", done"; case .failed: words += ", didn't work" }
        return words
    }

    /// The assistant's checklist, if any: done items struck through, the active one brightest.
    @ViewBuilder private var checklistRows: some View {
        let rows = model.visibleChecklist
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 7) {
                        Image(systemName: Self.symbol(for: item.state)).font(.system(size: 11))
                            .foregroundStyle(.white.opacity(item.state == .done ? 0.85 : item.state == .active ? 0.95 : 0.4))
                            .frame(width: 14)
                        Text(item.text).font(.system(size: 12)).lineLimit(1)
                            .foregroundStyle(.white.opacity(item.state == .active ? 0.95 : item.state == .done ? 0.5 : 0.6))
                            .strikethrough(item.state == .done, color: .white.opacity(0.35))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(item.text), \(Self.spoken(item.state))")
                }
            }
            .padding(.top, 6)
        }
    }

    static func symbol(for state: NotchModel.ChecklistItem.State) -> String {
        switch state { case .pending: return "circle"; case .active: return "circle.dotted.circle"; case .done: return "checkmark.circle.fill" }
    }
    static func spoken(_ state: NotchModel.ChecklistItem.State) -> String {
        switch state { case .pending: return "to do"; case .active: return "in progress"; case .done: return "done" }
    }

    private var confirm: some View {
        let request = model.approval ?? NotchModel.Approval(kind: .irreversible, detail: model.confirmation ?? "")
        return VStack(alignment: .leading, spacing: 10) {
            Label(request.kind == .plan ? "Here's my plan" : request.title, systemImage: request.kind == .plan ? "list.bullet.rectangle" : "hand.raised.fill")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            if request.kind == .plan {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(planLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                Text("Nothing is changed until you go ahead.").font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
            } else {
                Text(request.detail).font(.system(size: 12)).foregroundStyle(.white.opacity(0.8)).lineLimit(3)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                Text(request.kind == .irreversible ? "This cannot be undone." : request.reason).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45)).lineLimit(2)
            }
            HStack {
                Spacer()
                Button(request.kind == .plan ? "Not this plan" : "Don't allow") { model.resolveConfirmation(false) }.buttonStyle(NotchButton(prominent: false))
                Button(request.kind == .plan ? "Go ahead" : "Allow") { model.resolveConfirmation(true) }.buttonStyle(NotchButton(prominent: true))
                    .accessibilityHint(request.kind == .plan ? "Lets the assistant carry out this plan. It still asks before anything that cannot be undone." : "")
            }
        }
    }

    /// Height of the question's text, which the surface grows to fit (`NotchLayout.questionTextHeight`).
    private var questionHeight: CGFloat {
        phase == .question ? NotchLayout.questionTextHeight(model.question, notch: geometry.rect.size) : 0
    }

    /// A question from the assistant, laid out like the input: the question in the answer's type, the answers it
    /// offers as chips like the suggested requests, and a field straight on the surface with the send arrow as a bare
    /// glyph, beside a quiet "Skip". Several questions come one at a time, numbered. The surface grows to show the
    /// whole question, up to `NotchLayout.maxQuestionLines`; only a longer one scrolls, fading out where it is scrolled
    /// out of view (`ScrollFade`). Stills cut it off there instead, because `ImageRenderer` cannot draw a scroll view.
    private var questionView: some View {
        let notch = geometry.rect.size
        let canSend = !model.answerInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let placeholder = model.options.isEmpty ? "Type your answer" : "Or type your own"
        return VStack(alignment: .leading, spacing: NotchLayout.questionSpacing) {
            Label(model.questionCount > 1 ? "Question \(model.questionNumber) of \(model.questionCount)" : "A question", systemImage: "questionmark.bubble")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondary).labelStyle(NotchCaptionLabel())
            Group {
                let text = Text(model.question).font(.system(size: NotchLayout.questionFontSize)).lineSpacing(NotchLayout.questionLineSpacing)
                    .foregroundStyle(Theme.text)
                if !NotchLayout.questionScrolls(model.question, notch: notch) {
                    // Its full height, never fewer lines: the surface is measured to fit it.
                    text.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                } else if fixedPhase == nil {
                    ScrollView { text.frame(maxWidth: .infinity, alignment: .leading) }
                        .scrollFade()
                        .frame(height: questionHeight)
                } else {
                    text.frame(maxWidth: .infinity, maxHeight: questionHeight, alignment: .topLeading).clipped()
                }
            }
            .id(model.question)
            .transition(scrollingContentTransition)
            // The rows the layout measured, so the surface fits them exactly.
            let rows = NotchLayout.optionRows(model.options, notch: notch)
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: NotchLayout.chipSpacing) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: NotchLayout.chipSpacing) {
                            ForEach(row, id: \.self) { i in
                                let option = model.options[i]
                                // The measured width: one too wide for a row is truncated to it.
                                Button(option) { model.answerQuestion(option) }.buttonStyle(NotchChip())
                                    .frame(width: NotchLayout.chipWidth(option, limit: NotchLayout.questionContentWidth(notch: notch)))
                                    .accessibilityLabel("Answer: \(option)")
                            }
                        }
                    }
                }
                .id(model.options)
                .transition(contentTransition)
            }
            HStack(spacing: NotchLayout.inputSpacing) {
                if fixedPhase != nil {
                    Text(model.answerInput.isEmpty ? placeholder : model.answerInput).font(.system(size: NotchLayout.questionFontSize))
                        .foregroundStyle(model.answerInput.isEmpty ? Theme.tertiary : Theme.text).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("", text: $model.answerInput, prompt: Text(placeholder).foregroundStyle(Theme.tertiary))
                        .textFieldStyle(.plain).font(.system(size: NotchLayout.questionFontSize)).foregroundStyle(Theme.text).focused($focused)
                        .onSubmit { model.answerQuestion() }
                }
                Button("Skip") { model.skipQuestion() }.buttonStyle(NotchTextButton())
                    .accessibilityHint(model.questionNumber < model.questionCount ? "Goes on to the next question" : "Lets the assistant carry on without an answer")
                Button { model.answerQuestion() } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(NotchGlyphButton()).disabled(!canSend).accessibilityLabel("Send")
            }
            .frame(height: NotchLayout.questionRow)
        }
    }

    private var answer: some View {
        VStack(alignment: .leading, spacing: 8) {
            let text = Text(model.answer).font(.system(size: NotchLayout.answerFontSize)).lineSpacing(NotchLayout.answerLineSpacing).foregroundStyle(Theme.text)
            // The surface grows to fit the answer up to its maximum height; only taller answers scroll. Stills never
            // scroll because `ImageRenderer` cannot draw a scroll view.
            if NotchLayout.answerScrolls(model.answer, notch: geometry.rect.size) && fixedPhase == nil {
                // Text fades out where it is scrolled out of view, above and below, as in the request field.
                ScrollView { text.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .scrollFade()
            } else {
                text.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 6) {
                ForEach(Array(model.sources.prefix(3).enumerated()), id: \.offset) { _, s in
                    let name = Self.shortName(s)
                    Text(name).font(.system(size: 10)).lineLimit(1)
                        .padding(.horizontal, 9).padding(.vertical, 3).background(Theme.surface, in: Capsule()).foregroundStyle(Theme.secondary)
                        .accessibilityLabel("Source: \(name)")
                }
                Spacer()
                Button("Done") { model.dismiss() }.buttonStyle(NotchButton(prominent: false))
                if model.canContinue {
                    Button("Continue") { model.continueTask() }.buttonStyle(NotchButton(prominent: true))
                        .accessibilityHint("Lets the assistant carry on from where it stopped, with a fresh set of turns")
                }
            }
        }
    }

    /// An offer of help with a `Prompt`. Nothing happens unless the user accepts.
    private var promptView: some View {
        let p = model.prompt
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                Text(p?.title ?? "").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                Text(p?.source ?? "").font(.system(size: 11)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                Spacer()
            }
            Text(p?.detail ?? "").font(.system(size: 13)).foregroundStyle(.white.opacity(0.85)).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Text("Want a hand with this?").font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
                Spacer()
                Button("Not now") { model.dismissPrompt() }.buttonStyle(NotchButton(prominent: false))
                    .accessibilityHint("Closes this without doing anything")
                Button("Help me") { model.acceptPrompt() }.buttonStyle(NotchButton(prominent: true))
                    .accessibilityHint("Opens the assistant with this as the task, for you to change before you send it")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var error: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.white.opacity(0.85))
            Text(model.errorText).font(.system(size: 13)).foregroundStyle(.white.opacity(0.85)).lineLimit(3)
            Spacer()
            Button("Close") { model.dismiss() }.buttonStyle(NotchButton(prominent: false))
        }
    }

    private var stopButton: some View {
        Button { model.stop() } label: { Image(systemName: "stop.circle.fill").font(.system(size: 22)).foregroundStyle(Theme.secondary) }
            .buttonStyle(.plain).accessibilityLabel("Stop")
    }
}

private struct NotchDissolve: ViewModifier {
    let blur: CGFloat, opacity: Double, scale: CGFloat
    func body(content: Content) -> some View {
        content.blur(radius: blur).opacity(opacity).scaleEffect(scale, anchor: .top)
    }
}

/// Notch button: a white pill when `prominent`, otherwise an outlined pill.
struct NotchButton: ButtonStyle {
    var prominent: Bool
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .medium))
            .opacity(isEnabled ? 1 : 0.4)
            .padding(.horizontal, 15).padding(.vertical, 6)
            .foregroundStyle(prominent ? Color.black : Theme.text)
            .background {
                if prominent { Capsule().fill(Color.white.opacity(configuration.isPressed ? 0.78 : 0.95)) }
                else { Capsule().fill(Color.white.opacity(configuration.isPressed ? 0.12 : 0)).overlay(Capsule().strokeBorder(Theme.borderStrong, lineWidth: 1)) }
            }
            .contentShape(Capsule())
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// A chip: a gray capsule of short text, for the requests suggested under the input and the answers a question offers.
struct NotchChip: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: NotchLayout.chipFontSize, weight: .medium)).lineLimit(1).truncationMode(.tail)
            .padding(.horizontal, NotchLayout.chipPadding).frame(height: NotchLayout.chipHeight)
            .background(configuration.isPressed ? Theme.surfaceRaised : Theme.surface, in: Capsule())
            .foregroundStyle(.white.opacity(0.88))
            .contentShape(Capsule())
    }
}

/// A quiet text button with no outline, beside a field like the send arrow: secondary gray, dimmed when pressed.
struct NotchTextButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.secondary)
            .opacity(configuration.isPressed ? 0.55 : 1)
            .padding(.horizontal, 4).frame(height: NotchLayout.sendButton)
            .contentShape(Rectangle())
    }
}

/// A caption's icon and title, closer together than a `Label`'s default.
struct NotchCaptionLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon; configuration.title }
    }
}

/// A bare glyph button like Spotlight's microphone: a light-gray symbol with no outline, dimmed when disabled.
struct NotchGlyphButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 19, weight: .regular))
            .foregroundStyle(isEnabled ? Theme.text : Theme.tertiary.opacity(0.7))
            .opacity(configuration.isPressed ? 0.55 : 1)
            .frame(width: NotchLayout.sendButton, height: NotchLayout.sendButton)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.12), value: isEnabled)
    }
}
