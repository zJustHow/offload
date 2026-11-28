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
