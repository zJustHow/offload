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
            checklist: model.visibleChecklist.count, planLines: planLines(model).count, options: model.options.count,
            suggestions: model.visibleSuggestions.count)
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
        .onKeyPress(.escape) { model.dismiss(); return .handled }
        .onChange(of: phase) { _, p in if p == .input || (p == .question && model.options.isEmpty) { focused = true } }
        .onAppear { if phase == .input || (phase == .question && model.options.isEmpty) { focused = true } }
    }

    /// Content transition in and out of the notch: blur, fade and a slight top-anchored scale, timed by `morph`.
    private static let dissolve = AnyTransition.modifier(
        active: NotchDissolve(blur: 7, opacity: 0, scale: 0.97), identity: NotchDissolve(blur: 0, opacity: 1, scale: 1))

    /// Returns `t`, `.opacity` under Reduce Motion, or no transition for still renders, which capture the view on
    /// insertion while a transition would still hold it at zero opacity.
    private func still(_ t: AnyTransition) -> AnyTransition { fixedPhase != nil ? .identity : reduceMotion ? .opacity : t }
    private var contentTransition: AnyTransition { fixedPhase != nil ? .identity : reduceMotion ? .opacity : AnyTransition(.blurReplace) }   // cross-fade through a blur

    // MARK: - Content per phase

    @ViewBuilder private var content: some View {
        switch phase {
        case .hidden: EmptyView()
        case .input: inputRow.transition(contentTransition)
        case .thinking: thinking.transition(contentTransition)
        case .working: working.transition(contentTransition)
        case .confirm: confirm.transition(contentTransition)
        case .question: questionView.transition(contentTransition)
        case .answer: answer.transition(contentTransition)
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
                        Button { model.useSuggestion(suggestion) } label: {
                            Text(suggestion.label).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.tail)
                                .padding(.horizontal, 11).frame(height: 26)
                                .background(Theme.surface, in: Capsule())
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Suggested request: \(suggestion.label)")
                    }
                }
                .padding(.leading, 6)
                .transition(contentTransition)
            }
        }
    }

    private var field: some View {
        let placeholder = Self.placeholder
        let canSend = !model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 12) {
            if fixedPhase != nil {
                // `ImageRenderer` cannot draw AppKit-backed controls, so stills use static text.
                Text(model.input.isEmpty ? placeholder : model.input).font(.system(size: 18))
                    .foregroundStyle(model.input.isEmpty ? Theme.tertiary : Theme.text).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("", text: $model.input, prompt: Text(placeholder).foregroundStyle(Theme.tertiary))
                    .textFieldStyle(.plain).font(.system(size: 18)).foregroundStyle(Theme.text).focused($focused)
                    .onSubmit { model.submit() }
            }
            if model.refining {
                ThinkingDot(size: 7, phase: fixedPhase).accessibilityLabel("A better suggestion may still come")
            }
            Button { model.submit() } label: { Image(systemName: "arrow.up") }
                .buttonStyle(NotchGlyphButton())
                .disabled(!canSend)
                .accessibilityLabel("Send")
        }
        .padding(.leading, 6).padding(.trailing, 4).frame(height: 46)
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

    /// A question from the assistant: optional answer buttons, plus a text field for a free-form answer.
    private var questionView: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("A question", systemImage: "questionmark.bubble.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            Text(model.question).font(.system(size: 13)).foregroundStyle(.white.opacity(0.9)).lineLimit(3)
            ForEach(Array(model.options.enumerated()), id: \.offset) { _, option in
                Button { model.answerQuestion(option) } label: {
                    Text(option).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.white.opacity(0.92))
                }.buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                if fixedPhase != nil {
                    Text(model.answerInput.isEmpty ? (model.options.isEmpty ? "Type your answer" : "Or type your own answer") : model.answerInput)
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(model.answerInput.isEmpty ? 0.4 : 1)).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField(model.options.isEmpty ? "Type your answer" : "Or type your own answer", text: $model.answerInput)
                        .textFieldStyle(.plain).font(.system(size: 13)).foregroundStyle(.white).focused($focused)
                        .onSubmit { model.answerQuestion() }
                }
                Button("Skip") { model.skipQuestion() }.buttonStyle(NotchButton(prominent: false))
                Button("Send") { model.answerQuestion() }.buttonStyle(NotchButton(prominent: true)).disabled(model.answerInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private var answer: some View {
        VStack(alignment: .leading, spacing: 8) {
            let text = Text(model.answer).font(.system(size: NotchLayout.answerFontSize)).lineSpacing(NotchLayout.answerLineSpacing).foregroundStyle(Theme.text)
            // The surface grows to fit the answer up to its maximum height; only taller answers scroll. Stills never
            // scroll because `ImageRenderer` cannot draw a scroll view.
            if NotchLayout.answerScrolls(model.answer, notch: geometry.rect.size) && fixedPhase == nil {
                // Text fades out above the footer; the bottom padding lets the last line scroll clear of the fade.
                ScrollView { text.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 16) }
                    .mask(LinearGradient(stops: GlassFade.textStops(), startPoint: .top, endPoint: .bottom))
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

/// A bare glyph button like Spotlight's microphone: a light-gray symbol with no outline, dimmed when disabled.
struct NotchGlyphButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 19, weight: .regular))
            .foregroundStyle(isEnabled ? Theme.text : Theme.tertiary.opacity(0.7))
            .opacity(configuration.isPressed ? 0.55 : 1)
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.12), value: isEnabled)
    }
}
