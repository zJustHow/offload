import XCTest
import AppKit
@testable import OffloadUI

/// The steps the assistant is taking, live in the notch: the one in progress as the caption, the ones before it
/// trailing underneath.
@MainActor
final class NotchStepsTests: XCTestCase {
    private func working() -> NotchModel {
        let m = NotchModel(); m.present(); m.input = "reply to the landlord"; m.submit(); return m
    }

    func testAStepRunsUntilItEndsAndThenItIsThinking() {
        let m = working()
        XCTAssertNil(m.currentStep, "thinking before the first step")
        m.beginStep("Opening Mail", symbol: "macwindow")
        XCTAssertEqual(m.phase, .working)
        XCTAssertEqual(m.currentStep?.title, "Opening Mail")
        XCTAssertEqual(m.currentStep?.symbol, "macwindow")
        XCTAssertEqual(m.status, "Opening Mail")
        XCTAssertTrue(m.trail.isEmpty, "the current step is the caption, not a row")
        m.endStep()
        XCTAssertNil(m.currentStep, "between steps it is thinking")
        XCTAssertEqual(m.trail.map(\.title), ["Opening Mail"])
        XCTAssertEqual(m.trail.first?.state, .done)
    }

    func testTheTrailIsNewestFirstAndShort() {
        let m = working()
        for t in ["A", "B", "C", "D", "E"] { m.beginStep(t); m.endStep() }
        m.beginStep("F")
        XCTAssertEqual(m.currentStep?.title, "F")
        XCTAssertEqual(m.trail.map(\.title), ["E", "D", "C"])
        XCTAssertEqual(m.trail.count, NotchModel.maxTrailRows)
        XCTAssertLessThanOrEqual(m.activity.count, NotchModel.maxSteps)
    }

    func testAStepThatDidNotWorkIsMarked() {
        let m = working()
        m.beginStep("Clicking"); m.endStep(failed: true)
        m.beginStep("Looking at the screen")
        XCTAssertEqual(m.trail.first?.state, .failed)
        XCTAssertEqual(NotchView.spoken(m.trail[0]), "Clicking, didn't work")
    }

    func testTheSameStepAgainIsCountedNotRepeated() {
        let m = working()
        for _ in 0..<3 { m.beginStep("Looking at the screen"); m.endStep() }
        XCTAssertEqual(m.activity.count, 1)
        XCTAssertEqual(m.activity[0].count, 3)
        XCTAssertEqual(NotchView.caption(m.activity[0]), "Looking at the screen ×3")
        // A failed attempt is its own row: trying again after it is not more of the same.
        m.beginStep("Clicking"); m.endStep(failed: true)
        m.beginStep("Clicking")
        XCTAssertEqual(m.activity.map(\.title), ["Looking at the screen", "Clicking", "Clicking"])
    }

    func testANewStepEndsTheOneBefore() {
        // Events can arrive late: a new step means the previous one is over, even if its end has not arrived.
        let m = working()
        m.beginStep("Opening Mail")
        m.beginStep("Clicking")
        XCTAssertEqual(m.activity.map(\.state), [.done, .running])
        m.endStep()
        m.endStep()                                       // a stray end changes nothing
        XCTAssertEqual(m.activity.map(\.state), [.done, .done])
    }

    func testStepsDuringAnApprovalKeepTheApprovalOnScreen() async {
        let m = working()
        m.beginStep("Clicking")
        let allowed = Task { await m.requestConfirmation("press Send") }
        while m.phase != .confirm { await Task.yield() }
        m.endStep(failed: false)
        m.beginStep("Late step")
        XCTAssertEqual(m.phase, .confirm, "a step never takes the surface from a question to the user")
        m.resolveConfirmation(true)
        _ = await allowed.value
        XCTAssertEqual(m.phase, .working)
        XCTAssertEqual(m.currentStep?.title, "Late step")
    }

    func testStepsBelongToOneTaskAndOnlyWhileItRuns() {
        let idle = NotchModel()
        idle.beginStep("ignored"); idle.endStep()
        XCTAssertTrue(idle.activity.isEmpty)
        let m = working()
        m.beginStep("Opening Mail")
        m.finish(answer: "Done.")
        m.beginStep("after the answer")
        XCTAssertEqual(m.steps, ["Opening Mail"], "nothing is added once the answer is up")
        m.dismiss()
        XCTAssertTrue(m.activity.isEmpty)
        m.present(); m.input = "next"; m.submit()
        XCTAssertTrue(m.activity.isEmpty, "a new task starts with no steps")
    }

    func testTheSurfaceGrowsWithTheTrail() {
        let notch = CGSize(width: 185, height: 32)
        let header = NotchLayout.size(phase: .working, notch: notch, steps: 0).height
        let one = NotchLayout.size(phase: .working, notch: notch, steps: 1).height
        let full = NotchLayout.size(phase: .working, notch: notch, steps: NotchModel.maxTrailRows).height
        XCTAssertLessThan(header, one)
        XCTAssertLessThan(one, full)
        XCTAssertEqual(full, NotchLayout.size(phase: .working, notch: notch, steps: 50).height, "capped at the trail's length")
        XCTAssertGreaterThan(header, NotchLayout.size(phase: .thinking, notch: notch).height - 8, "the header alone has room for the stop button")
    }

    func testTrailRowsFadeWithAge() {
        let o = (0..<NotchModel.maxTrailRows).map(NotchView.trailOpacity(age:))
        XCTAssertEqual(o, o.sorted(by: >), "older rows are fainter")
        XCTAssertGreaterThanOrEqual(o.last ?? 0, 0.3, "still readable")
    }

    // MARK: Work the app started itself (a double tap)

    func testWorkTheAppStartsOpensOnTheStepsNotTheNotch() {
        let m = NotchModel()
        XCTAssertTrue(m.beginWork(status: "Looking at your screen"))
        XCTAssertEqual(m.phase, .thinking, "the full surface, with Stop")
        XCTAssertTrue(m.isShowingWork)
        m.beginStep("Looking at your screen", symbol: "eye")
        XCTAssertEqual(m.phase, .working)
        m.beginStep("Searching memory", symbol: "magnifyingglass")
        m.endStep()
        m.beginStep("Working out what you need", symbol: "sparkles")
        XCTAssertEqual(m.currentStep?.title, "Working out what you need")
        XCTAssertEqual(m.trail.map(\.title), ["Searching memory", "Looking at your screen"])

        m.finishWork(input: "reply that Friday works")
        XCTAssertEqual(m.phase, .input)
        XCTAssertEqual(m.input, "reply that Friday works")
        XCTAssertTrue(m.activity.isEmpty, "the steps are over once the input opens")
        XCTAssertFalse(m.isShowingWork)
    }

    func testWorkTheAppStartsNeverTakesOverWhatTheUserIsDoing() {
        let m = NotchModel()
        m.present(); m.input = "half typed"
        XCTAssertFalse(m.beginWork(status: "Looking at your screen"))
        XCTAssertEqual(m.phase, .input)
        XCTAssertEqual(m.input, "half typed")

        let running = working()
        XCTAssertFalse(running.beginWork(status: "Looking at your screen"), "a task is running")
        XCTAssertEqual(running.phase, .thinking)
    }

    func testStoppedWorkStaysClosed() {
        let m = NotchModel()
        m.beginWork(status: "Looking at your screen")
        m.stop()
        XCTAssertEqual(m.phase, .hidden)
        XCTAssertFalse(m.isShowingWork)
        m.finishWork(input: "late")
        XCTAssertEqual(m.phase, .hidden, "a result that arrives after Stop does not reopen the notch")
        XCTAssertEqual(m.input, "")
    }

    func testWorkCanStartOverAFinishedAnswer() {
        let m = working()
        m.finish(answer: "done")
        XCTAssertTrue(m.beginWork(status: "Looking at your screen"))
        XCTAssertEqual(m.answer, "", "the old answer is cleared")
    }
}

extension NotchRenderTests {
    /// The live steps are drawn in white and gray like everything else, inside their surface.
    func testLiveStepsAreDrawnInsideTheSurfaceInBlackWhiteAndGray() throws {
        let m = NotchModel(); m.present(); m.input = "x"; m.submit()
        m.beginStep("Searching your memory for “lease”", symbol: "magnifyingglass"); m.endStep()
        m.beginStep("Clicking", symbol: "cursorarrow.click"); m.endStep(failed: true)
        for _ in 0..<2 { m.beginStep("Looking at the screen", symbol: "eye"); m.endStep() }
        m.beginStep("Opening Mail", symbol: "macwindow")
        let img = try XCTUnwrap(render(m))
        let surface = NotchLayout.size(phase: .working, notch: geo.rect.size, steps: m.trail.count)
        XCTAssertEqual(m.trail.count, 3)
        XCTAssertLessThanOrEqual(surface.height + 40, NotchView.canvas.height)
        let w = Int(NotchView.canvas.width), h = Int(NotchView.canvas.height)
        XCTAssertLessThan(colorfulness(img, rows: stride(from: 0, to: h, by: 3), xRange: 0...(w - 1), step: 3, allowingLumen: true), 0.02)
        // Something is drawn on each trail row, below the caption.
        let left = Int((NotchView.canvas.width - surface.width) / 2) + 20
        func ink(_ rows: ClosedRange<Int>) -> Int {
            var n = 0
            for y in rows { for x in left...(left + 200) {
                guard let c = img.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.brightnessComponent > 0.25 { n += 1 }
            } }
            return n
        }
        let captionBottom = Int(geo.height) + 8 + 26
        for row in 0..<3 {
            let top = captionBottom + row * 20
            XCTAssertGreaterThan(ink(top...(top + 16)), 15, "trail row \(row) is drawn")
        }
    }
}
