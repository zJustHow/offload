import AppKit
import SwiftUI
import XCTest
@testable import OffloadUI

@MainActor
final class OnboardingModelTests: XCTestCase {
    func make(_ step: OnboardingModel.Step = .welcome) -> OnboardingModel {
        let m = OnboardingModel(startAt: step)
        m.sources = [SourceOption(id: "folders", title: "Folders", subtitle: "", symbol: "folder", style: .folders), SourceOption(id: "notes", title: "Notes", subtitle: "", symbol: "note.text")]
        return m
    }

    func testWalksTheWholeGuideForwardAndBack() {
        let m = make()
        var visited: [OnboardingModel.Step] = []
        m.onStepChanged = { visited.append($0) }
        m.toggle("notes", true)
        for _ in 0..<6 { m.performPrimary() }          // welcome -> sources -> permissions -> models -> about you -> privacy -> analyze
        XCTAssertEqual(m.step, .analyze)
        XCTAssertEqual(visited, [.sources, .permissions, .models, .aboutYou, .privacy, .analyze])
        m.back()
        XCTAssertEqual(m.step, .privacy)
        XCTAssertFalse(m.goingForward, "the screens slide the other way when going back")
        m.performPrimary()
        XCTAssertTrue(m.goingForward)
        XCTAssertFalse(make(.welcome).canGoBack)
        XCTAssertFalse(make(.done).canGoBack)
    }

    func testYouCannotLeaveTheSourcesStepWithNothingChosen() {
        let m = make(.sources)
        XCTAssertFalse(m.primaryEnabled)
        m.performPrimary()
        XCTAssertEqual(m.step, .sources, "nothing chosen: stay")
        var toggled: [(String, Bool)] = []
        m.onToggleSource = { toggled.append(($0, $1)) }
        m.toggle("notes", true)
        XCTAssertTrue(m.primaryEnabled)
        XCTAssertEqual(toggled.count, 1)
        XCTAssertEqual(m.chosenSources.map(\.id), ["notes"])
        m.toggle("notes", false)
        XCTAssertFalse(m.primaryEnabled)
        m.toggle("does-not-exist", true)   // unknown ids are ignored, not crashes
        XCTAssertEqual(toggled.count, 2)
    }

    func testPermissionsStepWarnsButNeverBlocks() {
        let m = make(.permissions)
        m.permissions = [PermissionRow(id: "fda", title: "FDA", detail: "", status: .needsAction, symbol: "x", required: true),
                         PermissionRow(id: "screen", title: "Screen", detail: "", status: .optional, symbol: "x", required: false)]
        XCTAssertEqual(m.missingRequired.map(\.id), ["fda"], "optional permissions never count as missing")
        XCTAssertEqual(m.primaryTitle, "Continue anyway")
        XCTAssertTrue(m.primaryEnabled)
        m.permissions[0].status = .ok
        XCTAssertEqual(m.primaryTitle, "Continue")
        m.performPrimary()
        XCTAssertEqual(m.step, .models)
    }

    func testTheAboutYouStepSavesThePastedSummaryWheneverTheUserLeavesIt() {
        let m = make(.aboutYou)
        var saved: [String] = [], asked: [String] = [], finished = 0
        m.onSaveSummary = { saved.append($0) }
        m.onAskForMemory = { asked.append($0) }
        m.onFinish = { finished += 1 }
        XCTAssertEqual(m.primaryTitle, "Not now", "it is optional")
        m.onAskForMemory?("claude")
        XCTAssertEqual(asked, ["claude"])
        m.summary = "- Lives in Chicago"
        XCTAssertEqual(m.primaryTitle, "Continue")
        m.performPrimary()
        XCTAssertEqual(m.step, .privacy)
        XCTAssertEqual(saved, ["- Lives in Chicago"], "going on saves it")
        m.back()
        XCTAssertEqual(m.step, .aboutYou)
        XCTAssertEqual(saved.count, 1, "arriving at the step saves nothing")
        m.back()
        XCTAssertEqual(m.step, .models)
        XCTAssertEqual(saved.count, 2, "going back saves it too")
        let skipping = make(.aboutYou)
        skipping.onSaveSummary = { saved.append($0) }
        skipping.onFinish = { finished += 1 }
        skipping.summary = "pasted, then skipped"
        skipping.skipAll()
        XCTAssertEqual(saved.last, "pasted, then skipped", "skipping the rest of the guide keeps what was pasted")
        XCTAssertEqual(finished, 1)
        let elsewhere = make(.privacy)
        elsewhere.onSaveSummary = { saved.append($0) }
        elsewhere.performPrimary()
        XCTAssertEqual(saved.count, 3, "other steps never touch the summary")
    }

    func testModelChoiceIgnoresUnavailableOptions() {
        let m = make(.models)
        m.models = [ModelOption(id: "builtin", title: "", subtitle: "", readiness: .ready, statusText: ""), ModelOption(id: "gone", title: "", subtitle: "", readiness: .unavailable, statusText: "")]
        var chosen: [String] = []
        m.onSelectModel = { chosen.append($0) }
        m.select(model: "gone"); m.select(model: "nope"); m.select(model: "builtin")
        XCTAssertEqual(chosen, ["builtin"])
        XCTAssertEqual(m.selectedModel, "builtin")
    }

    func testTheAnalysisStepAdaptsToWhatIsHappening() {
        let m = make(.analyze)
        var started = 0, stopped = 0, finished = 0
        m.onStartAnalysis = { started += 1 }; m.onStopAnalysis = { stopped += 1 }; m.onFinish = { finished += 1 }
        XCTAssertEqual(m.primaryTitle, "Start reading")
        m.performPrimary()
        XCTAssertEqual(started, 1)
        XCTAssertEqual(m.step, .analyze, "starting does not advance")
        m.analysis.phase = .running
        XCTAssertEqual(m.primaryTitle, "Keep going in the background")
        XCTAssertFalse(m.canGoBack, "no walking away mid-run by accident")
        m.performPrimary()
        XCTAssertEqual(m.step, .done, "the user may leave it running")
        XCTAssertEqual(started, 1, "…and it was not started twice")
        let done = make(.done)
        done.onFinish = { finished += 1 }
        XCTAssertEqual(done.primaryTitle, "Open Offload")
        done.performPrimary()
        done.skipAll()
        XCTAssertEqual(finished, 2, "the big button and skipping both leave the guide")
        XCTAssertEqual(OnboardingModel.Step.allCases.count, 8)
        XCTAssertEqual(make(.welcome).progress, 0); XCTAssertEqual(make(.done).progress, 1)
    }

    func testAnalysisStateFraction() {
        var a = AnalysisState()
        XCTAssertEqual(a.fraction, 0)
        a.total = 120; a.done = 30
        XCTAssertEqual(a.fraction, 0.25, accuracy: 1e-9)
        a.done = 500
        XCTAssertEqual(a.fraction, 1, "never beyond 100%")
    }
}

final class HomeTextTests: XCTestCase {
    func testGreetingFollowsTheClock() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        func at(_ h: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: 3, day: 3, hour: h))! }
        XCTAssertEqual(HomeText.greeting(at: at(8), calendar: cal), "Good morning")
        XCTAssertEqual(HomeText.greeting(at: at(13), calendar: cal), "Good afternoon")
        XCTAssertEqual(HomeText.greeting(at: at(20), calendar: cal), "Good evening")
        XCTAssertEqual(HomeText.greeting(at: at(2), calendar: cal), "Still up?")
    }

    func testRelativeTimes() {
        let now = Date()
        XCTAssertEqual(HomeText.relative(now.addingTimeInterval(-10), now: now), "just now")
        XCTAssertTrue(HomeText.relative(now.addingTimeInterval(-3 * 3600), now: now).contains("3 hours"))
        XCTAssertTrue(HomeText.relative(now.addingTimeInterval(-26 * 3600), now: now).contains("1 day") || HomeText.relative(now.addingTimeInterval(-26 * 3600), now: now).contains("yesterday"))
    }
}

/// Every screen must render something real (not an empty frame) and, when motion is off, identically twice.
@MainActor
final class ScreenRenderTests: XCTestCase {
    func render<V: View>(_ view: V) -> NSBitmapImageRep? {
        let r = ImageRenderer(content: view.environment(\.stillMotion, true)); r.scale = 1
        return r.cgImage.map { NSBitmapImageRep(cgImage: $0) }
    }
    /// Standard deviation of brightness over a sample: a blank or single-color image scores ~0.
    func variety(_ img: NSBitmapImageRep) -> Double {
        var vals = [Double]()
        for y in stride(from: 0, to: img.pixelsHigh, by: 9) { for x in stride(from: 0, to: img.pixelsWide, by: 9) {
            if let c = img.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) { vals.append(Double(c.redComponent + c.greenComponent + c.blueComponent) / 3) } } }
        let mean = vals.reduce(0, +) / Double(max(1, vals.count))
        return (vals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(max(1, vals.count))).squareRoot()
    }
    func fixture(_ step: OnboardingModel.Step) -> OnboardingModel {
        let m = OnboardingModel(startAt: step)
        m.sources = [SourceOption(id: "a", title: "Apple Notes", subtitle: "Your notes", symbol: "note.text", isOn: true)]
        m.permissions = [PermissionRow(id: "fda", title: "Full Disk Access", detail: "d", status: .needsAction, symbol: "internaldrive", required: true)]
        m.models = [ModelOption(id: "builtin", title: "Built in", subtitle: "s", readiness: .ready, statusText: "Ready")]
        return m
    }

    func testEveryOnboardingScreenRendersContent() throws {
        for step in OnboardingModel.Step.allCases {
            let img = try XCTUnwrap(render(OnboardingView(model: fixture(step), fixedPhase: 2.6)), "\(step)")
            XCTAssertEqual(img.pixelsWide, Int(OnboardingView.size.width))
            XCTAssertGreaterThan(variety(img), 0.03, "\(step) looks blank")
        }
    }

    /// Largest per-channel difference (0...255) between two same-sized renders.
    func maxDifference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Double {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return 255 }
        var worst = 0.0
        for y in 0..<a.pixelsHigh { for x in 0..<a.pixelsWide {
            guard let p = a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), let q = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return 255 }
            worst = max(worst, abs(p.redComponent - q.redComponent), abs(p.greenComponent - q.greenComponent), abs(p.blueComponent - q.blueComponent), abs(p.alphaComponent - q.alphaComponent))
        } }
        return worst * 255
    }

    /// The most saturated pixel on a coarse grid (0 for any black, white or gray). A hue anywhere shows
    /// up here, except the caret's light (`Lumen`'s pale gold and blue), which a few things wear.
    func maxSaturation(_ img: NSBitmapImageRep) -> Double {
        var worst = 0.0
        for y in stride(from: 0, to: img.pixelsHigh, by: 3) { for x in stride(from: 0, to: img.pixelsWide, by: 3) {
            guard let c = img.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if Lumen.allows(r: c.redComponent, g: c.greenComponent, b: c.blueComponent) { continue }
            let mx = max(c.redComponent, c.greenComponent, c.blueComponent), mn = min(c.redComponent, c.greenComponent, c.blueComponent)
            worst = max(worst, Double((mx - mn) * mx))
        } }
        return worst
    }

    /// The whole app is black, white and gray: no screen, glow, badge, button, progress bar or status icon may carry a
    /// hue, besides the caret's light on the breathing dot, the shimmering status and Offload's mark.
    func testNoScreenCarriesAHue() throws {
        var screens: [(String, NSBitmapImageRep?)] = []
        for step in OnboardingModel.Step.allCases {
            let m = fixture(step)
            var a = AnalysisState(); a.phase = .finished; a.stage = "Reading"; a.source = "Apple Notes"; a.done = 120; a.total = 120; a.kept = 97
            a.warnings = ["Apple Mail: Needs Full Disk Access"]
            m.analysis = a
            m.models += [ModelOption(id: "x", title: "Hosted", subtitle: "s", readiness: .needsSetup, statusText: "Needs setup"),
                         ModelOption(id: "y", title: "Other", subtitle: "s", readiness: .unavailable, statusText: "Unavailable")]
            screens.append(("onboarding \(step)", render(OnboardingView(model: m, fixedPhase: 2.6))))
        }
        for running in [false, true] {
            let home = HomeModel()
            home.data.itemsRead = 1284; home.data.suggestions = 3
            home.data.sources = [HealthStatus.ok, .needsAction, .unavailable, .optional].enumerated().map {
                HomeSource(id: "s\($0.offset)", title: "Source \($0.offset)", symbol: "note.text", itemCount: 3, status: $0.element, detail: "Up to date") }
            home.data.attention = [HomeAttention(id: "a", title: "Full Disk Access", detail: "Needed to read Messages", actionTitle: "Open", url: nil)]
            home.data.activity = [HomeActivity(id: "1", date: Date(), text: "Read 12 notes", isWarning: false), HomeActivity(id: "2", date: Date(), text: "Skipped a locked note", isWarning: true)]
            if running { var a = AnalysisState(); a.phase = .running; a.stage = "Reading"; a.source = "Apple Notes"; a.done = 34; a.total = 120; home.data.analysis = a }
            screens.append(("home running=\(running)", render(HomeView(model: home, fixedPhase: 2.6))))
        }
        enum Mode: String, CaseIterable { case read = "Read", edit = "Edit" }
        screens.append(("shared controls", render(VStack(alignment: .leading, spacing: 12) {
            PillPicker(selection: .constant(Mode.read), options: Mode.allCases, title: { $0.rawValue })
            SidebarRow(symbol: "gearshape", title: "Settings", selected: true) {}
            SidebarRow(symbol: "tray", title: "Mail", trailing: "640", status: .needsAction, action: nil)
            HStack(spacing: 10) { PillSwitch(isOn: .constant(true), label: "on"); PillSwitch(isOn: .constant(false), label: "off"); SendGlyph(enabled: true); SendGlyph(enabled: false) }
            HStack(spacing: 10) { Button("Primary") {}.buttonStyle(PrimaryButtonStyle()); Button("Quiet") {}.buttonStyle(QuietButtonStyle()); Button("Show in Finder") {}.buttonStyle(PlainLinkButtonStyle()) }
            ProgressBar(0.4).frame(width: 240)
        }.padding(20).frame(width: 420, height: 300, alignment: .topLeading).background(Theme.canvas))))
        screens.append(("screen edge glow", render(ZStack { Color.black; ScreenEdgeGlowView(visible: true, phase: 2.0).padding(2) }.frame(width: 500, height: 320))))
        for (name, img) in screens {
            let image = try XCTUnwrap(img, name)
            XCTAssertLessThan(maxSaturation(image), 0.02, "\(name): no colored pixels anywhere, besides the caret's light")
        }
        // The exception is narrow: an accent color is still caught.
        XCTAssertFalse(Lumen.allows(r: 0.2, g: 0.5, b: 0.95), "system blue is not the caret's light")
        XCTAssertFalse(Lumen.allows(r: 0.3, g: 0.8, b: 0.4), "green")
        XCTAssertFalse(Lumen.allows(r: 0.9, g: 0.2, b: 0.3), "red")
        XCTAssertTrue(Lumen.allows(r: Lumen.goldRGB.r, g: Lumen.goldRGB.g, b: Lumen.goldRGB.b))
        XCTAssertTrue(Lumen.allows(r: Lumen.coolRGB.r, g: Lumen.coolRGB.g, b: Lumen.coolRGB.b))
        XCTAssertTrue(Lumen.allows(r: 0.5, g: 0.5, b: 0.5), "grays are fine")
        XCTAssertTrue(Lumen.allows(r: 0.68, g: 0.69, b: 0.65), "the near-gray where the gold and blue overlap")
        XCTAssertFalse(Lumen.allows(r: 0.45, g: 0.6, b: 0.45), "but a visible green is not")
        // The palettes themselves, so a stray color is caught even when it is not on a screen above.
        for hex in IntelligenceStyle.hexes { XCTAssertTrue(((hex >> 16) & 0xFF) == ((hex >> 8) & 0xFF) && ((hex >> 8) & 0xFF) == (hex & 0xFF), String(hex, radix: 16)) }
        for c in [Theme.good, Theme.warn, Theme.secondary, Theme.tertiary] {
            let n = NSColor(c).usingColorSpace(.sRGB)!
            XCTAssertEqual(n.redComponent, n.greenComponent, accuracy: 0.001); XCTAssertEqual(n.greenComponent, n.blueComponent, accuracy: 0.001)
        }
    }

    func testStillsAreDeterministicAndHomeRenders() throws {
        // The welcome screen is static now (a flat mark), so the animated screen is the one that is reading.
        func reading() -> OnboardingModel {
            let m = fixture(.analyze)
            var a = AnalysisState(); a.phase = .running; a.stage = "Reading"; a.source = "Apple Notes"; a.done = 34; a.total = 120
            m.analysis = a
            return m
        }
        let a = try XCTUnwrap(render(OnboardingView(model: reading(), fixedPhase: 2.6)))
        let b = try XCTUnwrap(render(OnboardingView(model: reading(), fixedPhase: 2.6)))
        // Not bit-for-bit: the renderer's GPU blur differs by up to ~2/255 between its first renders and later ones
        // (measured; stable after warm-up). A moving animation would differ by far more.
        XCTAssertLessThan(maxDifference(a, b), 4, "with motion off the picture does not change")
        let other = try XCTUnwrap(render(OnboardingView(model: reading(), fixedPhase: 4.1)))
        XCTAssertGreaterThan(maxDifference(a, other), 12, "…while a different phase does visibly change it, so the check above can fail")
        let home = HomeModel()
        home.data.itemsRead = 1284; home.data.suggestions = 3
        home.data.sources = [HomeSource(id: "a", title: "Apple Notes", symbol: "note.text", itemCount: 3, status: .ok, detail: "Up to date")]
        XCTAssertGreaterThan(variety(try XCTUnwrap(render(HomeView(model: home, fixedPhase: 2.6)))), 0.03)
    }
}
