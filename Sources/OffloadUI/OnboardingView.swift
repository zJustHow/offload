import SwiftUI

/// The first-run guide: one screen per `OnboardingModel.Step`, sliding with the direction of travel (fading under
/// Reduce Motion).
public struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var fixedPhase: Double?

    public init(model: OnboardingModel, fixedPhase: Double? = nil) { self.model = model; self.fixedPhase = fixedPhase }

    public static let size = CGSize(width: 780, height: 690)

    public var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                header
                content
                    .id(model.step)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .opacity.combined(with: .offset(x: model.goingForward ? 36 : -36)),
                        removal: .opacity.combined(with: .offset(x: model.goingForward ? -36 : 36))))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                footer
            }
            .padding(.horizontal, 56).padding(.vertical, 26)
        }
        .animation(intelligentAnimation(.easeOut(duration: 0.28), reduceMotion: reduceMotion), value: model.step)
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Chrome

    private var header: some View {
        HStack {
            StepDots(count: OnboardingModel.Step.allCases.count, current: model.step.rawValue)
            Spacer()
            if model.step != .done { Button("Skip setup") { model.skipAll() }.buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(Theme.secondary) }
        }
        .frame(height: 24)
    }

    private var footer: some View {
        HStack {
            Button("Back") { model.back() }.buttonStyle(QuietButtonStyle()).opacity(model.canGoBack ? 1 : 0).disabled(!model.canGoBack)
            Spacer()
            Button(model.primaryTitle) { model.step == .done ? model.onFinish?() : model.performPrimary() }
                .buttonStyle(PrimaryButtonStyle()).disabled(!model.primaryEnabled)
                .keyboardShortcut(.defaultAction)
        }
        .frame(height: 40)
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .welcome: WelcomeScreen(fixedPhase: fixedPhase)
        case .sources: SourcesScreen(model: model)
        case .permissions: PermissionsScreen(model: model)
        case .models: ModelsScreen(model: model)
        case .aboutYou: AboutYouScreen(model: model)
        case .privacy: PrivacyScreen(model: model)
        case .analyze: AnalyzeScreen(model: model, fixedPhase: fixedPhase)
        case .done: DoneScreen(model: model)
        }
    }
}

// MARK: - Screens

private struct ScreenTitle: View {
    var title: String, subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Heading(title, size: 28)
            Text(subtitle).font(.system(size: 15)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 14)
    }
}

private struct WelcomeScreen: View {
    var fixedPhase: Double?
    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 4)
            AppMark(size: 64)
            VStack(spacing: 10) {
                Heading("Hello, I'm Offload.", size: 34)
                Text("I read the things you already keep on this Mac so I can find them again, and help with whatever you ask. Let's set me up.")
                    .font(.system(size: 15)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).frame(maxWidth: 520)
            }
            VStack(spacing: 10) {
                feature("lock.shield", "Reads on this Mac", "Your files, notes, mail and calendar are indexed locally, as they are. No model reads or summarizes them.")
                feature("person.text.rectangle", "You say who you are", "What you write on the Profile page is what I know about you.")
                feature("sparkles", "Ask, or hand it off", "Click the notch to ask a question or give me a task.")
            }
            .padding(16).surfaceCard().frame(maxWidth: 560)
            Spacer(minLength: 0)
        }
    }

    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 14) {
            SymbolBadge(symbol, size: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text(detail).font(.system(size: 13)).foregroundStyle(Theme.secondary)
            }
            Spacer()
        }
    }
}

private struct SourcesScreen: View {
    @ObservedObject var model: OnboardingModel
    var body: some View {
        VStack(spacing: 0) {
            ScreenTitle(title: "What should I read?", subtitle: "Pick where I should learn from. You can change this at any time in Settings.")
            AdaptiveScroll {
                VStack(spacing: 8) { ForEach(model.sources) { row($0) } }.padding(.vertical, 2)
            }
            if model.chosenSources.isEmpty {
                Text("Choose at least one to continue.").font(.system(size: 13)).foregroundStyle(Theme.secondary).padding(.top, 8)
            }
        }
    }

    private func buttonTitle(_ s: SourceOption) -> String {
        switch s.style {
        case .folders: return s.isOn ? "Add more…" : "Choose…"
        case .chats: return s.isOn ? "Change…" : "Choose chats…"
        default: return s.actionTitle ?? "Set up…"
        }
    }

    private func row(_ s: SourceOption) -> some View {
        HStack(spacing: 14) {
            SymbolBadge(s.symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text(s.subtitle).font(.system(size: 12)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    if let d = s.detail { Text(d).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondary) }
                    if s.needsFullDiskAccess { Label("Needs Full Disk Access", systemImage: "lock").font(.system(size: 11)).foregroundStyle(Theme.tertiary) }
                }
            }
            Spacer(minLength: 8)
            switch s.style {
            case .toggle:
                PillSwitch(isOn: Binding(get: { s.isOn }, set: { model.toggle(s.id, $0) }), label: s.title)
            case .folders, .chats, .action:
                Button(buttonTitle(s)) { model.onConfigureSource?(s.id) }.buttonStyle(QuietButtonStyle())
            }
        }
        .padding(14).surfaceCard()
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(s.isOn ? Theme.borderStrong : .clear, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

private struct PermissionsScreen: View {
    @ObservedObject var model: OnboardingModel
    var body: some View {
        VStack(spacing: 0) {
            ScreenTitle(title: "A few permissions", subtitle: model.missingRequired.isEmpty
                ? "Everything your sources need is already allowed. The rest are optional."
                : "macOS keeps your data behind permissions. Allow what your sources need; this page updates by itself when you come back.")
            AdaptiveScroll {
                VStack(alignment: .leading, spacing: 8) {
                    let needed = model.permissions.filter(\.required), optional = model.permissions.filter { !$0.required }
                    if !needed.isEmpty { section("Needed for the sources you chose"); ForEach(needed) { row($0) } }
                    if !optional.isEmpty { section("For the assistant (optional)").padding(.top, needed.isEmpty ? 0 : 8); ForEach(optional) { row($0) } }
                }
            }
        }
    }

    private func section(_ t: String) -> some View { Text(t).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.secondary).padding(.leading, 4) }

    private func row(_ p: PermissionRow) -> some View {
        HStack(spacing: 14) {
            SymbolBadge(p.symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text(p.detail).font(.system(size: 12)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if p.status == .ok { StatusDot(.ok) }
            else if let url = p.settingsURL {
                Button("Open Settings") { model.onRequestPermission?(p.id); model.onOpenSettings?(url) }.buttonStyle(QuietButtonStyle())
            } else { Button("Allow") { model.onRequestPermission?(p.id) }.buttonStyle(QuietButtonStyle()) }
        }
        .padding(14).surfaceCard()
    }
}

private struct ModelsScreen: View {
    @ObservedObject var model: OnboardingModel
    var body: some View {
        VStack(spacing: 0) {
            ScreenTitle(title: "How should I think?", subtitle: "Reading your items uses no model at all. Choose what answers your questions and helps with tasks.")
            AdaptiveScroll { VStack(spacing: 8) { ForEach(model.models) { row($0) } } }
        }
    }

    private func row(_ m: ModelOption) -> some View {
        let selected = model.selectedModel == m.id
        return Button { model.select(model: m.id) } label: {
            HStack(spacing: 14) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle").font(.system(size: 18)).foregroundStyle(selected ? Theme.text : Theme.tertiary)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(m.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                        if let b = m.badge { Text(b).font(.system(size: 11, weight: .medium)).padding(.horizontal, 8).padding(.vertical, 2).background(Capsule().fill(Theme.surfaceRaised)).foregroundStyle(Theme.text) }
                    }
                    Text(m.subtitle).font(.system(size: 12)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(m.statusText).font(.system(size: 11, weight: .medium)).foregroundStyle(m.readiness == .ready ? Theme.secondary : m.readiness == .needsSetup ? Theme.text : Theme.tertiary)
                }
                Spacer()
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading).surfaceCard()
            .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(selected ? Theme.text.opacity(0.7) : .clear, lineWidth: 1.2))
            .opacity(m.readiness == .unavailable ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// Optional step that imports what ChatGPT or Claude remember about the user: ask one for a summary, paste the
/// answer. The result is the profile summary, also editable in Settings > Profile.
private struct AboutYouScreen: View {
    @ObservedObject var model: OnboardingModel
    var body: some View {
        VStack(spacing: 0) {
            ScreenTitle(title: "What do ChatGPT and Claude know about you?",
                        subtitle: "If you use one of them, it may already remember a lot about you. Bring that here, so I start out knowing you. You can skip this and add it later in Settings → Profile.")
            VStack(alignment: .leading, spacing: 12) {
                step(1, "Ask for a summary", "Opens in your browser with the question filled in. It is also copied, in case the page leaves the box empty.")
                HStack(spacing: 10) {
                    Button { model.onAskForMemory?("chatgpt") } label: { Label("Ask ChatGPT", systemImage: "arrow.up.right") }
                    Button { model.onAskForMemory?("claude") } label: { Label("Ask Claude", systemImage: "arrow.up.right") }
                }
                .buttonStyle(QuietButtonStyle()).padding(.leading, 38)
                step(2, "Paste the answer here", "Read it first: what you keep is given to the assistant with every request.")
                // A vertically growing TextField rather than a TextEditor.
                ScrollView {
                    TextField("", text: $model.summary, prompt: Text("Paste what ChatGPT or Claude wrote about you").foregroundStyle(Theme.tertiary), axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 13)).foregroundStyle(Theme.text)
                        .frame(maxWidth: .infinity, alignment: .topLeading).padding(12)
                }
                .frame(maxWidth: .infinity, minHeight: 150, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.border))
                .accessibilityLabel("Personal summary")
            }
            .padding(16).surfaceCard()
        }
    }

    private func step(_ n: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
                .frame(width: 26, height: 26).background(Circle().fill(Theme.surfaceRaised))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct PrivacyScreen: View {
    @ObservedObject var model: OnboardingModel
    var body: some View {
        VStack(spacing: 0) {
            ScreenTitle(title: "Your data, your call", subtitle: "Here is exactly what happens with what I read.")
            VStack(spacing: 10) {
                point("internaldrive", "Stays on this Mac", "The search index and your settings live in a folder on this Mac. Nothing is uploaded unless you choose a cloud model.")
                point("eye.slash", "Identifiers are removed", "Card numbers, ID numbers, passports and passwords are removed from text before anything is stored. Everything else you chose is indexed as it is.")
                point("cloud", "If you picked a cloud model", "It is given the excerpts that answer a question or a task (identifiers already removed), and your profile. Those are sent to the provider when they are used.")
            }
            Spacer(minLength: 0)
        }
    }

    private func point(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 14) {
            SymbolBadge(symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(14).surfaceCard()
    }
}

private struct AnalyzeScreen: View {
    @ObservedObject var model: OnboardingModel
    var fixedPhase: Double?
    var body: some View {
        let a = model.analysis
        VStack(spacing: 18) {
            Spacer(minLength: 0)
            switch a.phase {
            case .idle:
                AppMark(size: 56)
                VStack(spacing: 8) {
                    Heading("Ready to read", size: 28)
                    Text("I'll go through \(model.chosenSources.count == 1 ? "your chosen source" : "\(model.chosenSources.count) sources"), one item at a time, on this Mac. The first pass can take a while; you can keep using your Mac.")
                        .font(.system(size: 15)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).frame(maxWidth: 480)
                }
                HStack { ForEach(model.chosenSources.prefix(5)) { s in Label(s.title, systemImage: s.symbol).font(.system(size: 12)).padding(.horizontal, 10).padding(.vertical, 5).background(Capsule().fill(Theme.surface)).foregroundStyle(Theme.text) } }
            case .running:
                ThinkingDot(size: 14, phase: fixedPhase)
                VStack(spacing: 6) {
                    ShimmerText(a.source.map { "Reading \($0)" } ?? a.stage, font: .system(size: 20, weight: .semibold), phase: fixedPhase)
                    if a.total > 0 { Text("\(a.done) of \(a.total)").font(.system(size: 13)).foregroundStyle(Theme.secondary).contentTransition(.numericText()) }
                    if let t = a.currentTitle { Text(t).font(.system(size: 12)).foregroundStyle(Theme.tertiary).lineLimit(1).frame(maxWidth: 420) }
                }
                ProgressBar(a.fraction).frame(maxWidth: 440)
                counters(a)
                HStack(spacing: 12) {
                    Button("Stop") { model.onStopAnalysis?() }.buttonStyle(QuietButtonStyle())
                }
                Text("You don't have to wait here. I'll carry on in the background.").font(.system(size: 12)).foregroundStyle(Theme.tertiary)
            case .finished, .stopped:
                Image(systemName: a.phase == .finished ? "checkmark.circle.fill" : "pause.circle.fill").font(.system(size: 48)).foregroundStyle(Theme.text)
                VStack(spacing: 6) {
                    Heading(a.phase == .finished ? "All read" : "Paused", size: 28)
                    Text(a.phase == .finished ? "I read \(a.kept) items." : "I read \(a.kept) items so far. I'll pick up where I left off next time.")
                        .font(.system(size: 15)).foregroundStyle(Theme.secondary)
                }
                counters(a)
                ForEach(a.warnings.prefix(2), id: \.self) { w in Label(w, systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(Theme.secondary).frame(maxWidth: 480, alignment: .leading) }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    private func counters(_ a: AnalysisState) -> some View {
        HStack(spacing: 10) { StatTile("\(a.kept)", "indexed"); StatTile("\(a.skipped)", "empty or unreadable") }.frame(maxWidth: 440)
    }
}

private struct DoneScreen: View {
    @ObservedObject var model: OnboardingModel
    var body: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 0)
            AppMark(size: 56)
            Heading("You're all set.", size: 34)
            Text("Here is how to reach me.").font(.system(size: 15)).foregroundStyle(Theme.secondary)
            VStack(spacing: 10) {
                tip("rectangle.topthird.inset.filled", "Click the notch", "or press ⌘⇧Space. Ask a question, or give me a task to do.")
                tip("text.bubble", "Double-tap the right ⌘ key", "for help with what is on your screen: it drafts a reply to a message, or suggests what to ask.")
                tip("sparkles", "The ✦ in your menu bar", "has everything else: analyze now, suggestions, settings.")
            }
            .padding(16).surfaceCard().frame(maxWidth: 560)
            Spacer(minLength: 0)
        }
    }

    private func tip(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 14) {
            SymbolBadge(symbol, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.secondary)
            }
            Spacer()
        }
    }
}
