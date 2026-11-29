import SwiftUI

/// The assistant that lives in the notch. It grows out of the notch's own silhouette and shrinks back
/// when it is done. It is black, white and gray: no colored glow, no accent colors. The exception is
/// the caret's faint light (`Lumen`), on the text caret (`GlowCaret`, drawn by AppKit outside this
/// view), the breathing dot and the lit letters of the shimmering status.
public struct NotchView: View {
    @ObservedObject var model: NotchModel
    let geometry: NotchGeometry
    /// A fixed animation clock for still renders; nil means "use the real clock".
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
            phase: model.phase, notch: geometry.rect.size, steps: model.trail.count, answerLength: model.answer.count,
            checklist: model.visibleChecklist.count, planLines: planLines(model).count, options: model.options.count)
    }

    /// Where the surface sits in the panel (top-left origin): centered, against the top edge, plus a
    /// little slack around it. Computed from the layout rather than measured, so it is right from the
    /// first frame and never depends on SwiftUI reporting a preference back.
    static func interactiveRect(model: NotchModel, geometry: NotchGeometry) -> CGRect {
        guard model.phase != .hidden else { return .zero }
        let s = surfaceSize(model: model, geometry: geometry)
        return CGRect(x: (canvas.width - s.width) / 2, y: 0, width: s.width, height: s.height).insetBy(dx: -24, dy: -8)
    }
    /// The open surface dissolves from black into frosted glass along its bottom edge.
    private var fade: Double { NotchLayout.fadesToGlass(phase: phase) ? 1 : 0 }
    /// Content keeps the same distance from the surface's straight sides on every notch: the concave
    /// top corners grow with the notch's depth, so the inset grows with them (22 pt open at a 32-pt notch).
    private var sideInset: CGFloat { NotchLayout.radii(phase: phase, notchHeight: geometry.height).top + (phase == .compact ? 4 : 12) }
    private var shape: NotchShape { let r = NotchLayout.radii(phase: phase, notchHeight: geometry.height); return NotchShape(topRadius: r.top, bottomRadius: r.bottom) }

    private var visible: Bool { phase != .hidden }
    /// Opening and morphing use one spring; closing uses a curve that ends without a bounce.
    private var morph: Animation {
        if reduceMotion { return visible ? .easeInOut(duration: 0.24) : .easeOut(duration: 0.18) }
        return visible ? IntelligenceStyle.notchSpring : IntelligenceStyle.notchRetract
    }

    /// The surface is never removed. When hidden it is exactly the hardware notch (its size and its
    /// corner), so opening swells out of the real cutout and closing retracts back into it, the way a
    /// physical shape would, rather than fading in and out on top of it. The panel orders out once the
    /// retract has played (see `NotchWindowController`). Without a hardware notch there is nothing to
    /// hide in, so there the shape also fades as it shrinks.
    public var body: some View {
        ZStack(alignment: .top) {
            NotchSurface(shape: shape, fade: fade, shadowOpacity: visible ? 0.55 : 0)
                .opacity(visible || geometry.hasHardwareNotch ? 1 : 0)
            ZStack(alignment: .top) {
                if visible {
                    // Laid out at its own size and clipped by the moving shape, so text never reflows while
                    // the surface grows or shrinks. A view being removed keeps its last frame, so on close
                    // the content dissolves as it was, while the shape draws it back into the notch.
                    content
                        .padding(.top, phase == .compact ? 0 : geometry.height + 8).padding(.horizontal, sideInset).padding(.bottom, phase == .compact ? 0 : 14)
                        .frame(width: size.width, height: size.height, alignment: .top)
                        .compositingGroup()
                        .transition(still(Self.dissolve))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipShape(shape)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        // The whole notch sits a touch smaller while tucked in, so it reads as being drawn into the cutout.
        .scaleEffect(reduceMotion || visible || !geometry.hasHardwareNotch ? 1 : 0.94, anchor: .top)
        .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .top)
        // Reduce Motion: surfaces still change size and content, but with a quick ease, not a spring.
        .animation(fixedPhase != nil ? nil : morph, value: phase)
        .animation(reduceMotion ? nil : IntelligenceStyle.entrance, value: model.activity)
        .animation(reduceMotion ? nil : IntelligenceStyle.entrance, value: model.checklist)
        .onKeyPress(.escape) { model.dismiss(); return .handled }
        .onChange(of: phase) { _, p in if p == .input || (p == .question && model.options.isEmpty) { focused = true } }
        .onAppear { if phase == .input || (phase == .question && model.options.isEmpty) { focused = true } }
    }

    /// Content arriving out of the notch and dissolving back into it: a blur, a fade and a slight
    /// top-anchored scale, timed by the surface's own spring or retract curve.
    private static let dissolve = AnyTransition.modifier(
        active: NotchDissolve(blur: 7, opacity: 0, scale: 0.97), identity: NotchDissolve(blur: 0, opacity: 1, scale: 1))

    /// Still renders (previews, tests) capture a view the instant it is inserted, when a transition
    /// would still hold it at zero opacity; they get no transition at all.
    private func still(_ t: AnyTransition) -> AnyTransition { fixedPhase != nil ? .identity : reduceMotion ? .opacity : t }
    private var contentTransition: AnyTransition { fixedPhase != nil ? .identity : reduceMotion ? .opacity : AnyTransition(.blurReplace) }   // Apple's "replace" cross-fade through a blur

    // MARK: content per phase

    @ViewBuilder private var content: some View {
        switch phase {
        case .hidden: EmptyView()
        case .compact: compact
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

    /// Lives in the menu-bar band beside the hardware notch: orb on the left, a short status on the right.
    private var compact: some View {
        HStack(spacing: 0) {
            ThinkingDot(size: 9, phase: fixedPhase)
            Spacer(minLength: geometry.width)
            Text(model.status).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
        .frame(height: geometry.height)
    }

    /// Spotlight's field: the surface itself is the field, with the text straight on the black-to-glass
    /// fade (no box of its own, which would cut across the fade) and the send arrow as a bare glyph at
    /// the end, like Spotlight's microphone. There is no mode to pick: the assistant works out from the
    /// words whether to answer, draft a reply or act.
    private var inputRow: some View {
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
            Button { model.submit() } label: { Image(systemName: "arrow.up") }
                .buttonStyle(NotchGlyphButton())
                .disabled(!canSend)
                .accessibilityLabel("Send")
        }
        .padding(.leading, 6).padding(.trailing, 4).frame(height: 46)
    }

    /// A source's file name, cut in the middle when long, so a few capsules and the buttons fit on one row.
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

    /// What the assistant is doing right now, in a few words, with the steps before it trailing off underneath:
    /// newest first, each a little fainter, marked when it did not work. Between steps it is thinking.
    private var working: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 12) {
                ThinkingDot(size: 11, phase: fixedPhase)
                let caption = model.currentStep.map(Self.caption) ?? "Thinking…"
                ShimmerText(caption, phase: fixedPhase).lineLimit(1)
                    .id(caption)                       // a new step replaces the caption through a blur, not a jump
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

    /// A step's title, with how many times in a row it was done.
    static func caption(_ step: NotchModel.Step) -> String { step.count > 1 ? "\(step.title) ×\(step.count)" : step.title }

    /// The faintness of a trail row: the step just before the current one is the clearest.
    static func trailOpacity(age: Int) -> Double { max(0.3, 0.62 - 0.14 * Double(age)) }

    private func stepRow(_ step: NotchModel.Step, age: Int) -> some View {
        let opacity = Self.trailOpacity(age: age)
        // As wide as the dot and as far from the text, so the symbols line up under it and the titles under the caption.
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

    /// The assistant's own checklist, when it keeps one: done, in progress, still to do.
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

    /// A question from the assistant while it works: answer buttons when it has a few likely answers,
    /// and always a field to type something else.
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
            let text = Text(model.answer).font(.system(size: 15)).lineSpacing(3).foregroundStyle(Theme.text)
            // Only long answers need a scroll view (and `ImageRenderer` cannot draw one for stills).
            if model.answer.count > NotchLayout.longAnswer && fixedPhase == nil {
                // The text fades out above the footer, and the padding lets the last line scroll clear of the fade.
                ScrollView { text.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 16) }
                    .mask(LinearGradient(stops: GlassFade.textStops(), startPoint: .top, endPoint: .bottom))
            } else {
                text.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 6) {
                // A draft's buttons need the room, so it shows fewer sources.
                ForEach(Array(model.sources.prefix(model.isDraft ? 2 : 3).enumerated()), id: \.offset) { _, s in
                    let name = Self.shortName(s)
                    Text(name).font(.system(size: 10)).lineLimit(1)
                        .padding(.horizontal, 9).padding(.vertical, 3).background(Theme.surface, in: Capsule()).foregroundStyle(Theme.secondary)
                        .accessibilityLabel("Source: \(name)")
                }
                Spacer()
                if model.isDraft {
                    Button(model.copied ? "Copied" : "Copy") { model.copyDraft() }.buttonStyle(NotchButton(prominent: false))
                    Button("Insert") { model.insertDraft() }.buttonStyle(NotchButton(prominent: true))
                        .accessibilityHint("Pastes the draft into the field you were using. It is not sent.")
                }
                Button("Done") { model.dismiss() }.buttonStyle(NotchButton(prominent: false))   // always there, with or without sources
            }
        }
    }

    /// The assistant noticed something and asks whether to help. Nothing happens unless the user says so.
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

/// The notch's buttons are ChatGPT's: a white pill for the one thing to press, an outlined pill for the rest.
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

/// A bare glyph button, in the style of Spotlight's microphone: a thin light-gray symbol with no
/// circle or outline around it. Bright when it can be pressed, dim when there is nothing to do.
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
