import XCTest
import SwiftUI
import AppKit
@testable import OffloadUI

/// Opens the real notch panel over a backdrop and saves screenshots of what `ImageRenderer` cannot draw: the live
/// glass along the bottom edge and the glowing caret. Opt-in, since it puts windows on screen and needs Screen
/// Recording: `OFFLOAD_LIVE_NOTCH=<dir> swift test --filter NotchLiveTests`. `OFFLOAD_LIVE_NOTCH_PLAIN=1` uses a plain
/// light-gray backdrop instead of the dark window and stripes.
@MainActor
final class NotchLiveTests: XCTestCase {
    func testTheGlassAndTheCaretOnScreen() throws {
        guard let out = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_NOTCH"] else { throw XCTSkip("set OFFLOAD_LIVE_NOTCH=<dir> to run") }
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        // Light appearance is the harder case: the notch must look the same in either mode.
        NSApp.appearance = NSAppearance(named: .aqua)
        defer { NSApp.appearance = nil }
        let model = NotchModel()
        let controller = NotchWindowController(model: model)
        let g = controller.geometry
        let frame = NSRect(x: g.rect.midX - NotchView.canvas.width / 2, y: g.screenFrame.maxY - 300, width: NotchView.canvas.width, height: 300)
        let back = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let plain = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_NOTCH_PLAIN"] != nil
        back.contentView = NSHostingView(rootView: ZStack(alignment: .topLeading) {
            Color(white: 0.9)
            if !plain {
            HStack(spacing: 0) { ForEach(0..<17) { i in (i % 2 == 0 ? Color(white: 0.95) : Color(white: 0.55)).frame(width: 20) } }.padding(.leading, 330)
            Color(white: 0.13).frame(width: 260, height: 300).overlay(alignment: .topTrailing) {
                Text("Analyze now").font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 6).overlay(Capsule().stroke(.white.opacity(0.4)))
                    .padding(.top, 110).padding(.trailing, 20)
            }
            }
        })
        back.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        back.orderFrontRegardless()
        controller.install()
        defer { controller.uninstall(); back.orderOut(nil) }

        func shoot(_ name: String, after wait: TimeInterval) throws {
            RunLoop.main.run(until: Date().addingTimeInterval(wait))
            let top = NSScreen.screens[0].frame.maxY
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-R", "\(Int(frame.minX)),\(Int(top - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))", "\(out)/notch-live-\(name).png"]
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
        model.present()
        try shoot("input-empty", after: 1.6)
        // With another window key, the field's placeholder must stay light gray.
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        other.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        other.makeKeyAndOrderFront(nil)
        try shoot("input-not-key", after: 0.8)
        other.orderOut(nil)
        let panel = try XCTUnwrap(NSApp.windows.first { $0 is NotchPanel })
        panel.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let editor = try XCTUnwrap(NSApp.windows.compactMap { $0.firstResponder as? NSTextView }.first, "the field has focus")
        XCTAssertEqual(editor.insertionPointColor, .clear, "the system caret is hidden; the glowing one is drawn instead")
        editor.insertText("When is my flight", replacementRange: NSRange(location: NSNotFound, length: 0))
        // The caret blinks, so several frames are taken to catch it lit.
        for i in 0..<3 { try shoot("input-typed-\(i)", after: i == 0 ? 0.1 : 0.25) }
        // A long request wraps and the surface extends downward, with the caret on the last line.
        editor.insertText(", and whether the budget report can wait until Monday morning since I'm out on Thursday",
                          replacementRange: NSRange(location: NSNotFound, length: 0))
        for i in 0..<3 { try shoot("input-long-\(i)", after: i == 0 ? 0.6 : 0.25) }
        let field = try XCTUnwrap(sequence(first: editor as NSView, next: \.superview).first { $0 is NotchInputScrollView } as? NotchInputScrollView)
        XCTAssertGreaterThan(field.frame.height, NotchLayout.inputLineHeight, "it wraps")
        XCTAssertEqual(field.frame.height, NotchLayout.inputTextHeight(model.input, notch: g.rect.size, refining: false), "the surface fits it")
        // Past six lines it scrolls: the lines above fade out instead of being cut off.
        editor.insertText(". Also: book the 9:40 train, move my dentist to Wednesday, tell Sam the draft is late, order more coffee filters before Friday, "
                          + "and remind me on Sunday evening to pack the charger, the passport and the printed boarding pass for the trip.",
                          replacementRange: NSRange(location: NSNotFound, length: 0))
        try shoot("input-scrolled", after: 0.7)
        XCTAssertTrue(field.fadesTop, "scrolled to the caret at the end")
        XCTAssertFalse(field.fadesBottom)
        // Back at the top, the lines below fade instead.
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        try shoot("input-scrolled-top", after: 0.5)
        XCTAssertFalse(field.fadesTop); XCTAssertTrue(field.fadesBottom)
        // Cleared by the user, then by the app (as after sending): the placeholder returns in light gray.
        editor.selectAll(nil); editor.deleteBackward(nil)
        try shoot("input-cleared-by-hand", after: 0.5)
        editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        model.input = ""
        try shoot("input-cleared-by-app", after: 0.5)
        // Dismissed and reopened.
        model.dismiss(); RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        model.present()
        try shoot("input-reopened", after: 1.0)
        model.dismiss()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
    }

    /// A long answer, and a long question, come in at the top and stay there, and fade like the request field where
    /// they are scrolled out of view: at the top only the bottom fades, in the middle both edges, at the end only the
    /// top. They once came in scrolled 4.5 to 6 pt, their first line cut off, because the transition's scale moved
    /// the AppKit clip view (`NotchView.scrollingContentTransition`).
    func testLongTextComesInAtTheTopAndFadesWhereItIsScrolled() throws {
        guard let out = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_NOTCH"] else { throw XCTSkip("set OFFLOAD_LIVE_NOTCH=<dir> to run") }
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let model = NotchModel()
        let controller = NotchWindowController(model: model)
        let g = controller.geometry
        let frame = NSRect(x: g.rect.midX - NotchView.canvas.width / 2, y: g.screenFrame.maxY - 520, width: NotchView.canvas.width, height: 520)
        let back = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        back.contentView = NSHostingView(rootView: Color(white: 0.9))
        back.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        back.orderFrontRegardless()
        controller.install()
        defer { controller.uninstall(); back.orderOut(nil) }
        let panel = try XCTUnwrap(NSApp.windows.first { $0 is NotchPanel })

        func shoot(_ name: String, after wait: TimeInterval) throws {
            RunLoop.main.run(until: Date().addingTimeInterval(wait))
            let top = NSScreen.screens[0].frame.maxY
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-R", "\(Int(frame.minX)),\(Int(top - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))", "\(out)/notch-live-\(name).png"]
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
        /// Waits out the transition, returning the new scroll view (not `old`, which may still be leaving) and the
        /// furthest it was ever scrolled meanwhile.
        func settle(replacing old: NSScrollView? = nil) throws -> (NSScrollView, CGFloat) {
            var furthest: CGFloat = 0
            func current() -> NSScrollView? { Self.scrollViews(in: panel.contentView!).first { $0 !== old } }
            let start = Date()
            while Date().timeIntervalSince(start) < 1.2 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                if let s = current() { furthest = max(furthest, abs(s.contentView.bounds.minY)) }
            }
            return (try XCTUnwrap(current(), "it scrolls"), furthest)
        }
        func scroll(_ s: NSScrollView, to y: CGFloat) { s.contentView.scroll(to: NSPoint(x: 0, y: y)); s.reflectScrolledClipView(s.contentView) }

        let answer = (1...9).map { i in
            "Part \(i). I've filled in every required field on the application, but I haven't submitted it. Please look it over and "
                + "click \"Submit application\" yourself. Your name, email, phone, résumé and LinkedIn came from your profile."
        }.joined(separator: "\n\n")
        XCTAssertTrue(NotchLayout.answerScrolls(answer, notch: g.rect.size))
        // As in use: the notch is open, thinking, when the answer arrives.
        model.present(); model.input = "fill in the form"; model.submit()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        model.finish(answer: answer)
        let (scroller, furthest) = try settle()
        XCTAssertLessThan(furthest, 0.5, "it stays at the top while it comes in")
        try shoot("answer-top", after: 0.1)
        let end = (scroller.documentView?.frame.height ?? 0) - scroller.contentView.bounds.height
        XCTAssertGreaterThan(end, 60)
        scroll(scroller, to: 6)
        try shoot("answer-scrolled-a-little", after: 0.4)
        scroll(scroller, to: end / 2)
        try shoot("answer-middle", after: 0.4)
        scroll(scroller, to: end)
        try shoot("answer-end", after: 0.4)

        // A question past eight lines scrolls the same way.
        let question = (1...6).map { i in "Point \(i): the form asks whether you need visa sponsorship now or in the future, and I am not sure which you meant." }
            .joined(separator: " ")
        XCTAssertTrue(NotchLayout.questionScrolls(question, notch: g.rect.size))
        Task { _ = await model.requestAnswer(question: question, options: ["Yes", "No"]) }
        let (asked, askedFurthest) = try settle(replacing: scroller)
        XCTAssertLessThan(askedFurthest, 0.5, "the question stays at the top while it comes in")
        try shoot("question-top", after: 0.1)
        scroll(asked, to: (asked.documentView?.frame.height ?? 0) - asked.contentView.bounds.height)
        try shoot("question-end", after: 0.4)
        model.dismiss()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }
}

/// Screenshots the frosted glass of Home and the first-run guide over a backdrop, in windows set up like
/// `WindowManager`'s. Opt-in via `OFFLOAD_LIVE_NOTCH`.
@MainActor
final class HomeLiveTests: XCTestCase {
    func testTheFrostedMainAreaOnScreen() throws {
        try shoot(HomeView(model: HomeModel()), size: HomeView.size, name: "home-live")
    }

    func testTheFrostedGuideOnScreen() throws {
        try shoot(OnboardingView(model: OnboardingModel(startAt: .welcome)), size: OnboardingView.size, name: "onboarding-live")
    }

    private func shoot<V: View>(_ view: V, size: CGSize, name: String) throws {
        guard let out = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_NOTCH"] else { throw XCTSkip("set OFFLOAD_LIVE_NOTCH=<dir> to run") }
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = NSScreen.screens[0].frame
        let origin = NSPoint(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2)
        let shot = NSRect(x: origin.x - 60, y: origin.y - 60, width: size.width + 120, height: size.height + 120)
        let back = NSWindow(contentRect: shot, styleMask: [.borderless], backing: .buffered, defer: false)
        back.contentView = NSHostingView(rootView: ZStack(alignment: .topLeading) {
            Color(white: 0.9)
            HStack(spacing: 0) { ForEach(0..<60) { i in (i % 2 == 0 ? Color(white: 0.95) : Color(white: 0.55)).frame(width: 20) } }.padding(.top, 420)
            Text("A window behind").font(.system(size: 64, weight: .heavy)).foregroundStyle(.blue).padding(.top, 220).padding(.leading, 380)
        })
        back.level = .floating; back.orderFrontRegardless()
        let w = NSWindow(contentRect: NSRect(origin: origin, size: size), styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: .darkAqua)
        w.titlebarAppearsTransparent = true; w.titleVisibility = .hidden
        w.backgroundColor = NSColor(calibratedWhite: 0.129, alpha: 1)
        w.contentView = NSHostingView(rootView: view)
        w.setFrameOrigin(origin)
        w.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        w.orderFrontRegardless()
        defer { w.orderOut(nil); back.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-R", "\(Int(shot.minX)),\(Int(screen.maxY - shot.maxY)),\(Int(shot.width)),\(Int(shot.height))", "\(out)/\(name).png"]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }
}

/// Checks the glowing caret (`GlowCaret` in a `NotchContainerView`, as the notch has it) in a one-line field and a
/// multi-line editor, the two kinds of text view the notch shows. Opt-in via `OFFLOAD_LIVE_NOTCH`. A test runner
/// cannot become the active app, so a non-activating panel stands in.
@MainActor
final class GlowCaretLiveTests: XCTestCase {
    private struct Fields: View {
        @State var search = ""
        @State var note = ""
        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                SearchField(text: $search, prompt: "Search your notes")
                TextEditor(text: $note).font(.system(size: 14)).scrollContentBackground(.hidden)
                    .padding(8).background(Theme.surface, in: RoundedRectangle(cornerRadius: 12)).frame(height: 160)
            }
            .padding(24).frame(width: 520, height: 280).background(Theme.canvas).environment(\.colorScheme, .dark)
        }
    }

    func testTheCaretInAFieldAndAnEditor() throws {
        guard let out = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_NOTCH"] else { throw XCTSkip("set OFFLOAD_LIVE_NOTCH=<dir> to run") }
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = NSScreen.screens[0].frame
        let w = NotchPanel(contentRect: NSRect(x: screen.midX - 260, y: screen.midY - 140, width: 520, height: 280), styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        w.level = .floating
        w.appearance = NSAppearance(named: .darkAqua)
        let container = NotchContainerView(frame: NSRect(x: 0, y: 0, width: 520, height: 280))
        let hosting = NSHostingView(rootView: Fields())
        hosting.frame = container.bounds; hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        w.contentView = container
        let caret = GlowCaret(window: w)
        defer { caret.invalidate(); w.orderOut(nil) }
        w.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        func editors() -> [NSTextView] {
            func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
            return all(w.contentView!).compactMap { $0 as? NSTextView }.filter { $0.isEditable }
        }
        func shoot(_ name: String) throws {
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            let f = w.frame
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(screen.maxY - f.maxY)),\(Int(f.width)),\(Int(f.height))", "\(out)/caret-\(name).png"]
            try p.run(); p.waitUntilExit()
        }
        // Focuses the search field as a click would.
        if let field = (w.contentView.map { v -> [NSView] in func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }; return all(v) } ?? []).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable }) {
            w.makeFirstResponder(field)
            try shoot("field-empty")
            (w.firstResponder as? NSTextView)?.insertText("lease", replacementRange: NSRange(location: NSNotFound, length: 0))
            try shoot("field-typed")
        }
        let editor = try XCTUnwrap(editors().first { !$0.isFieldEditor }, "the multi-line editor")
        w.makeFirstResponder(editor)
        try shoot("editor-empty")
        editor.insertText("First line\nSecond", replacementRange: NSRange(location: NSNotFound, length: 0))
        try shoot("editor-typed")
        XCTAssertEqual(editor.insertionPointColor, .clear, "the system caret is hidden in the editor too")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(caret.isShowingCaret, "the glowing caret is drawn in the focused editor")
        // After sending, the field keeps focus while it fades out, but the caret must disappear immediately.
        caret.isActive = false
        XCTAssertFalse(caret.isShowingCaret, "gone the moment the surface stops taking text")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(caret.isShowingCaret, "and the tracker does not bring it back while the field still has focus")
        caret.isActive = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(caret.isShowingCaret, "back when there is a field again")
    }
}
