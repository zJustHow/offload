import AppKit
import OffloadUI
import SwiftUI

/// The app icon: a near-black squircle with a white disc and black sparkle, on the macOS icon grid (artwork inset to
/// 80% of the canvas).
struct AppIconArt: View {
    var side: CGFloat
    var body: some View {
        let art = side * 0.8, corner = art * 0.2237
        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(LinearGradient(colors: [Color(hex: 0x2A2A2A), Color(hex: 0x1A1A1A), Color(hex: 0x0D0D0D)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: art, height: art)
                .shadow(color: .black.opacity(0.35), radius: side * 0.02, y: side * 0.012)
            Circle().fill(Color.white.opacity(0.96)).frame(width: art * 0.56, height: art * 0.56)
            Image(systemName: "sparkle").resizable().scaledToFit().foregroundStyle(Color.black)
                .frame(width: art * 0.27, height: art * 0.27)
        }
        .frame(width: side, height: side)
        .environment(\.stillMotion, true)
    }
}

/// Renders the UI to PNG files for inspection without running the app: `offload-previews <output-directory>`.
/// `offload-previews --icon <name.iconset>` writes the app icon set instead.
@main
struct Previews {
    @MainActor static func main() async {
        if CommandLine.arguments.dropFirst().first == "--icon" {
            let out = URL(fileURLWithPath: CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "AppIcon.iconset", isDirectory: true)
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            for (base, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
                let px = base * scale
                let r = ImageRenderer(content: AppIconArt(side: CGFloat(px))); r.scale = 1
                guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { print("FAILED \(px)"); exit(1) }
                try? png.write(to: out.appendingPathComponent("icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"))
            }
            print("wrote \(out.path)"); return
        }
        let dir = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A 14-inch MacBook Pro's notch: 185 x 32 pt on a 1512-pt-wide screen.
        let geo = NotchGeometry.compute(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), safeAreaTop: 32,
            topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32))
        let phase = 2.6

        func scene(_ model: NotchModel, glowPhase: Double = phase, height: CGFloat = 330) -> some View {
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(hex: 0x3A3A3A), Color(hex: 0x262626), Color(hex: 0x101010)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Rectangle().fill(.black.opacity(0.28)).frame(height: geo.height).frame(maxHeight: .infinity, alignment: .top)
                NotchShape(topRadius: 6, bottomRadius: 12).fill(.black).frame(width: geo.width, height: geo.height)   // stand-in for the hardware notch
                NotchView(model: model, geometry: geo, fixedPhase: glowPhase)
            }
            .frame(width: 760, height: NotchView.canvas.height, alignment: .top)
            .frame(width: 760, height: height, alignment: .top)   // crop from the top edge, where the panel is anchored
            .clipped()
        }

        func save<V: View>(_ view: V, _ name: String, size: CGSize? = nil) {
            let r = ImageRenderer(content: view)
            r.scale = 2
            if let size { r.proposedSize = ProposedViewSize(size) }
            guard let cg = r.cgImage else { print("FAILED to render \(name)"); return }
            let rep = NSBitmapImageRep(cgImage: cg)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name + ".png"))
            print("wrote \(name).png \(cg.width)x\(cg.height)")
        }

        let input = NotchModel(); input.present()
        save(scene(input), "notch-input")

        // A double tap opened with an early suggestion from earlier cases, others under it, and the model still refining.
        let suggested = NotchModel(); suggested.beginWork(status: "Looking at your screen")
        suggested.finishWork(input: "summarize this article",
                             suggestions: [.init("summarize this article"), .init("translate it into Chinese"), .init("save it to my reading list")],
                             refining: true)
        save(scene(suggested), "notch-input-suggestions")
        let crowded = NotchModel(); crowded.beginWork(status: "Looking at your screen")
        crowded.finishWork(input: "回复他说周五可以", suggestions: [.init("回复他说周五可以"), .init("reply that I'll look at the budget report tomorrow morning"),
                                                       .init("forward it to the finance team with a short note"), .init("翻译成中文")])
        save(scene(crowded), "notch-input-suggestions-long")
        // A long request wraps and the surface extends downward, here with a suggestion under it.
        let long = NotchModel(); long.beginWork(status: "Looking at your screen")
        long.finishWork(input: "reply to Priya that Friday works for lunch, and ask whether the budget report can wait until Monday morning since I'm out on Thursday",
                        suggestions: [.init("translate it into Chinese")])
        save(scene(long), "notch-input-long")
        // Past six lines the field scrolls to the end, and the line above fades out.
        let scrolled = NotchModel(); scrolled.present()
        scrolled.input = "reply to Priya that Friday works for lunch, and ask whether the budget report can wait until Monday morning since I'm out on "
            + "Thursday. Also: book the 9:40 train, move my dentist to Wednesday, tell Sam the draft is late, order more coffee filters before "
            + "Friday, and remind me on Sunday evening to pack the charger and the passport."
        save(scene(scrolled), "notch-input-scrolled")

        let thinking = NotchModel(); thinking.present(); thinking.input = "when is my flight"; thinking.submit()
        save(scene(thinking), "notch-thinking")
        save(scene(thinking, glowPhase: 5.1), "notch-thinking-b")

        let working = NotchModel(); working.present(); working.input = "reply"; working.submit()
        for (s, symbol, failed) in [("Searching your memory for “landlord”", "magnifyingglass", false), ("Opening Mail", "macwindow", false),
                                    ("Clicking", "cursorarrow.click", true), ("Looking at the screen", "eye", false), ("Looking at the screen", "eye", false)] {
            working.beginStep(s, symbol: symbol); working.endStep(failed: failed)
        }
        working.beginStep("Typing", symbol: "keyboard")
        save(scene(working), "notch-working")

        let confirm = NotchModel(); confirm.present(); confirm.input = "x"; confirm.submit(); confirm.addStep("Sending")
        Task { @MainActor in _ = await confirm.requestConfirmation("click(x=812, y=640): press Send to email the lease question to Mr. Alvarez") }
        await Task.yield()
        save(scene(confirm), "notch-confirm")

        let checklist = NotchModel(); checklist.present(); checklist.input = "reply"; checklist.submit()
        for s in ["Searching your memory for “landlord”", "Opening Mail"] { checklist.addStep(s) }
        checklist.setChecklist([.init("Find the lease", .done), .init("Open the email from Mr. Alvarez", .done), .init("Write the reply", .active), .init("Check the deposit reference", .pending), .init("Show you the draft", .pending)])
        save(scene(checklist), "notch-working-checklist")

        let plan = NotchModel(); plan.present(); plan.input = "x"; plan.submit(); plan.addStep("Looking around")
        Task { @MainActor in _ = await plan.requestApproval(.init(kind: .plan, detail: "Plan: 1. Open Mail and find the thread with Mr. Alvarez 2. Read the question about the deposit 3. Write a reply using the lease and the deposit reference 4. Leave it as a draft for you to send")) }
        await Task.yield()
        save(scene(plan), "notch-plan")

        let external = NotchModel(); external.present(); external.input = "x"; external.submit(); external.addStep("Adding a task")
        Task { @MainActor in _ = await external.requestApproval(.init(kind: .needsApproval, detail: "mcp__tasks__create_task(title=Call Mr. Alvarez about the deposit)", reason: "'mcp__tasks__create_task' comes from an external server and needs your approval")) }
        await Task.yield()
        save(scene(external), "notch-approval-external")

        let choice = NotchModel(); choice.present(); choice.input = "x"; choice.submit(); choice.addStep("Writing the reply")
        Task { @MainActor in _ = await choice.requestAnswer(question: "Which email address should I reply from?", options: ["work@acme.com", "me@home.org", "Both threads"]) }
        await Task.yield()
        save(scene(choice), "notch-question-options")

        let typed = NotchModel(); typed.present(); typed.input = "x"; typed.submit(); typed.addStep("Booking")
        Task { @MainActor in _ = await typed.requestAnswer(question: "What time on Friday works for the call?") }
        await Task.yield()
        save(scene(typed), "notch-question-text")
        // Several questions come one at a time, numbered; a long one gets every line, and its answers wrap onto rows.
        let several = NotchModel(); several.present(); several.input = "x"; several.submit(); several.addStep("Filling in the application")
        Task { @MainActor in _ = await several.requestAnswers([
            .init("Name, email, phone, Resume.pdf and LinkedIn are filled in, and the University of Chicago Bachelor's entry is there "
                  + "(the site had it saved). What should I put as the graduation date?",
                  options: ["June 2027", "The date on my resume", "Leave it blank for now"]),
            .init("Do you need visa sponsorship?", options: ["Yes", "No"]),
            .init("How did you hear about the role?"),
        ]) }
        await Task.yield()
        save(scene(several), "notch-question-several")

        let answer = NotchModel(); answer.present(); answer.input = "x"; answer.submit()
        answer.finish(answer: "Your flight is UA 837 from San Francisco to Shanghai Pudong on March 3 at 11:40, seat 24A. The confirmation code is K7P2QX. The return leg is on March 21 with a layover in Tokyo.", sources: ["Flight Booking", "Home/Travel.md"])
        save(scene(answer), "notch-answer")

        // A long answer: capped height, solid black at the top fading into glass at the bottom.
        let longAnswer = NotchModel(); longAnswer.present(); longAnswer.input = "x"; longAnswer.submit()
        longAnswer.finish(answer: String(repeating: "Your flight is UA 837 from San Francisco to Shanghai Pudong on March 3 at 11:40, seat 24A. The confirmation code is K7P2QX. ", count: 6), sources: ["Flight Booking", "Home/Travel.md"])
        save(scene(longAnswer, height: 480), "notch-answer-long")

        // A short answer with many lines: the surface must grow to fit every line.
        let letter = NotchModel(); letter.present(); letter.input = "what did I tell Professor Kim?"; letter.submit()
        letter.finish(answer: "Dear Professor Kim,\n\nThank you for your note about the reading group.\n\nI can meet on Tuesday at 2pm, or any time on Thursday afternoon if that suits you better.\n\nBest regards,\nAlex", sources: ["Mail from Professor Kim"])
        save(scene(letter, height: 480), "notch-answer-lines")

        let err = NotchModel(); err.present(); err.input = "x"; err.submit(); err.fail("Claude usage limit reached. Try again later.")
        save(scene(err), "notch-error")

        // Glow ring at four moments, to check that the colors loop seamlessly and drift.
        let ring = HStack(spacing: 28) {
            ForEach([0.0, 1.3, 2.6, 3.9], id: \.self) { t in
                IntelligenceGlow(shape: RoundedRectangle(cornerRadius: 26, style: .continuous), phase: t, intensity: 1, lineWidth: 2.5).frame(width: 150, height: 110)
            }
        }.padding(40).background(Color.black)
        save(ring, "glow-frames")

        let kit = ZStack {
            AppBackground()
            VStack(spacing: 16) {
                HStack(spacing: 10) {
                    ThinkingDot(size: 12, phase: 1.5)
                    ShimmerText("Thinking about your question…", font: .system(size: 16, weight: .medium), phase: 0.9)
                }
                Text("Where did I put the landlord's number?").foregroundStyle(Theme.text).padding(.horizontal, 16).padding(.vertical, 11)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .frame(width: 440, alignment: .trailing)
                DividedStack {
                    ForEach(["Confirm the term sheet with Orion by Friday", "Renew the car insurance before March 12"], id: \.self) { s in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Suggestion").font(.caption).foregroundStyle(Theme.secondary)
                            Text(s).foregroundStyle(Theme.text).font(.headline)
                        }.padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.frame(width: 440)
                HStack(spacing: 10) {
                    Button("Continue") {}.buttonStyle(PrimaryButtonStyle())
                    Button("Not now") {}.buttonStyle(QuietButtonStyle())
                    PillSwitch(isOn: .constant(true), label: "On"); PillSwitch(isOn: .constant(false), label: "Off")
                    SendGlyph(enabled: true, size: 34); SendGlyph(enabled: false, size: 34)
                }
                ProgressBar(0.4).frame(width: 440)
            }
        }.frame(width: 560, height: 360)
        save(kit, "ui-kit")

        // First-run guide: every step.
        for (name, step, analysis) in [("welcome", OnboardingModel.Step.welcome, AnalysisState()), ("sources", .sources, AnalysisState()), ("permissions", .permissions, AnalysisState()),
                                       ("models", .models, AnalysisState()), ("about-you", .aboutYou, AnalysisState()), ("privacy", .privacy, AnalysisState()), ("analyze-idle", .analyze, AnalysisState()),
                                       ("analyze-running", .analyze, Fixtures.running), ("analyze-done", .analyze, Fixtures.finished), ("done", .done, AnalysisState())] {
            let m = Fixtures.onboarding(step, analysis: analysis)
            save(OnboardingView(model: m, fixedPhase: 2.6).environment(\.stillMotion, true), "onboarding-\(name)")
        }

        save(HomeView(model: Fixtures.home(), fixedPhase: 2.6).environment(\.stillMotion, true), "home")
        save(HomeView(model: Fixtures.home(running: true), fixedPhase: 2.6).environment(\.stillMotion, true), "home-running")

        // Shaped like a MacBook with a notch: rounded top corners, square bottom ones.
        let edge = ZStack { Color(hex: 0x101010); ScreenEdgeGlowView(visible: true, phase: 2.0, corners: RectangleCornerRadii(topLeading: 19.5, topTrailing: 19.5)).padding(2) }.frame(width: 640, height: 400)
        save(edge, "edge-glow")
    }
}
