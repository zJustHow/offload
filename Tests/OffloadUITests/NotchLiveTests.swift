import XCTest
import SwiftUI
import AppKit
@testable import OffloadUI

/// Opens the real notch panel over a backdrop (a dark window beside light stripes) and saves screenshots,
/// to look at what `ImageRenderer` cannot draw: the live frosted glass along the bottom edge and the
/// glowing caret. Opt-in, because it puts windows on screen and needs Screen Recording for whatever
/// runs it: `OFFLOAD_LIVE_NOTCH=<dir> swift test --filter NotchLiveTests`. Add `OFFLOAD_LIVE_NOTCH_PLAIN=1`
/// for a plain light-gray backdrop instead (like a light desktop).
@MainActor
final class NotchLiveTests: XCTestCase {
    func testTheGlassAndTheCaretOnScreen() throws {
        guard let out = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_NOTCH"] else { throw XCTSkip("set OFFLOAD_LIVE_NOTCH=<dir> to run") }
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        // The Mac may be in light mode; the notch must look the same either way, so test the harder case.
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
        // Not the key window (another app or window in front): the field must stay light gray too.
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
        // The caret blinks, so a few frames apart: at least one catches it lit.
        for i in 0..<3 { try shoot("input-typed-\(i)", after: i == 0 ? 0.1 : 0.25) }
        // Cleared after use (deleted by hand, then by the app as after sending): the placeholder comes back light gray.
        editor.selectAll(nil); editor.deleteBackward(nil)
        try shoot("input-cleared-by-hand", after: 0.5)
        editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        model.input = ""
        try shoot("input-cleared-by-app", after: 0.5)
        // Closed and opened again, the way it is used all day.
        model.dismiss(); RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        model.present()
        try shoot("input-reopened", after: 1.0)
        model.dismiss()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
    }
}

/// Opens Home in a window set up as `WindowManager` does, over a backdrop, and saves a screenshot to
/// look at the frosted glass in its main area. Opt-in, like the notch one above.
@MainActor
final class HomeLiveTests: XCTestCase {
    func testTheFrostedMainAreaOnScreen() throws {
        guard let out = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_NOTCH"] else { throw XCTSkip("set OFFLOAD_LIVE_NOTCH=<dir> to run") }
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let size = HomeView.size
        let screen = NSScreen.screens[0].frame
        let origin = NSPoint(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2)
        let shot = NSRect(x: origin.x - 60, y: origin.y - 60, width: size.width + 120, height: size.height + 120)
        let back = NSWindow(contentRect: shot, styleMask: [.borderless], backing: .buffered, defer: false)
        back.contentView = NSHostingView(rootView: ZStack(alignment: .topLeading) {
            Color(white: 0.9)
            HStack(spacing: 0) { ForEach(0..<60) { i in (i % 2 == 0 ? Color(white: 0.95) : Color(white: 0.55)).frame(width: 20) } }.padding(.top, 420)
            Text("A window behind Home").font(.system(size: 64, weight: .heavy)).foregroundStyle(.blue).padding(.top, 220).padding(.leading, 380)
        })
        back.level = .floating; back.orderFrontRegardless()
        let w = NSWindow(contentRect: NSRect(origin: origin, size: size), styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: .darkAqua)
        w.titlebarAppearsTransparent = true; w.titleVisibility = .hidden
        w.backgroundColor = NSColor(calibratedWhite: 0.129, alpha: 1)
        let model = HomeModel()
        w.contentView = NSHostingView(rootView: HomeView(model: model))
        w.setFrameOrigin(origin)
        w.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        w.orderFrontRegardless()
        defer { w.orderOut(nil); back.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-R", "\(Int(shot.minX)),\(Int(screen.maxY - shot.maxY)),\(Int(shot.width)),\(Int(shot.height))", "\(out)/home-live.png"]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }
}

/// The glowing caret in an app window's content, set up as `WindowManager` does (`GlowCaretHostView`
/// plus a `GlowCaret`): a one-line field and a multi-line editor. Opt-in, like the ones above. A test
/// runner cannot make itself the active app, so an ordinary window would never take keyboard focus;
/// a panel that takes focus without activating (as the notch's does) stands in for it.
@MainActor
final class AppWindowCaretLiveTests: XCTestCase {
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
        w.contentView = GlowCaretHostView(content: NSHostingView(rootView: Fields()))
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
            p.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(screen.maxY - f.maxY)),\(Int(f.width)),\(Int(f.height))", "\(out)/app-caret-\(name).png"]
            try p.run(); p.waitUntilExit()
        }
        // The search field: click into it the way a user would, through the window's first responder.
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
        // Sending leaves the field focused while it dissolves out; the caret must go at once all the same.
        caret.isActive = false
        XCTAssertFalse(caret.isShowingCaret, "gone the moment the surface stops taking text")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(caret.isShowingCaret, "and the tracker does not bring it back while the field still has focus")
        caret.isActive = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(caret.isShowingCaret, "back when there is a field again")
    }
}
