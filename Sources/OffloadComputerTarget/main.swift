import AppKit

// A target for the computer-control tools: one opaque, full-screen window that covers everything else on the
// display, and writes a JSON line for every real event it receives (clicks, keys, scrolls) to a log file. Its big buttons
// are only drawn, so accessibility cannot see them; the DELTA button and NAME field below them are real controls.
//
//   offload-target --log <file> [--code 4821] [--timeout 60]
//
// Ways out, because it covers the whole screen: it quits by itself after the timeout, the QUIT button in the
// bottom-right corner, and Control-Option-Command-Q. Positions in the log are screen points, origin top-left,
// the same space as `NSScreen.main.frame` with the y axis flipped, which is what a screenshot's pixels map to.

var logPath = "target.jsonl", code = "4821", timeout = 60.0, hidePositions = false
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    switch args.removeFirst() {
    case "--log": logPath = args.removeFirst()
    case "--code": code = args.removeFirst()
    case "--timeout": timeout = Double(args.removeFirst()) ?? timeout
    case "--hide-positions": hidePositions = true      // so the buttons can only be found by looking at them
    default: break
    }
}

FileManager.default.createFile(atPath: logPath, contents: nil)
let logHandle = FileHandle(forWritingAtPath: logPath)!
let logLock = NSLock()
func log(_ object: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
    data.append(0x0A)
    logLock.lock(); logHandle.write(data); logLock.unlock()
}

let screen = NSScreen.main!
func topLeft(_ p: NSPoint) -> [Double] { [Double(p.x - screen.frame.minX), Double(screen.frame.maxY - p.y)] }
func modifiers(_ e: NSEvent) -> [String] {
    var m: [String] = []
    if e.modifierFlags.contains(.command) { m.append("command") }
    if e.modifierFlags.contains(.shift) { m.append("shift") }
    if e.modifierFlags.contains(.option) { m.append("option") }
    if e.modifierFlags.contains(.control) { m.append("control") }
    return m
}

/// Ordinary scrollable content: every cell says which row and column it is, so a screenshot shows where the view is.
final class Sheet: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.08, alpha: 1).setFill(); bounds.fill()
        for r in 0..<80 { for c in 0..<8 {
            let cell = NSRect(x: CGFloat(c) * 320, y: CGFloat(r) * 40, width: 320, height: 40)
            guard cell.intersects(dirtyRect) else { continue }
            ("R\(String(format: "%02d", r)) C\(c)" as NSString).draw(at: NSPoint(x: cell.minX + 16, y: cell.minY + 7),
                withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 22, weight: .medium), .foregroundColor: NSColor(white: r % 2 == 0 ? 0.95 : 0.7, alpha: 1)])
        } }
    }
}

/// A real NSScrollView that records each wheel event it gets and, separately, where its content ended up.
final class ScrollPane: NSScrollView {
    override func scrollWheel(with e: NSEvent) {
        log(["event": "scroll", "dx": Double(e.scrollingDeltaX), "dy": Double(e.scrollingDeltaY), "precise": e.hasPreciseScrollingDeltas,
             "invertedFromDevice": e.isDirectionInvertedFromDevice, "point": topLeft(NSEvent.mouseLocation)])
        let before = contentView.bounds.origin
        super.scrollWheel(with: e)
        log(["event": "scrollview", "originBefore": [Double(before.x), Double(before.y)], "originAfter": [Double(contentView.bounds.origin.x), Double(contentView.bounds.origin.y)],
             "hasH": hasHorizontalScroller, "hScrollerEnabled": horizontalScroller?.isEnabled ?? false, "docWidth": Double(documentView?.frame.width ?? 0),
             "contentWidth": Double(contentSize.width), "predominant": usesPredominantAxisScrolling, "phase": Int(e.phase.rawValue), "momentum": Int(e.momentumPhase.rawValue)])
    }
}

final class Root: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var typed = "" { didSet { needsDisplay = true } }
    var scroller: ScrollPane!
    /// Real AppKit controls, unlike the buttons above, which are only drawn: these are what an accessibility tree lists.
    let delta = NSButton(title: "DELTA", target: nil, action: nil)
    let nameField = NSTextField(frame: .zero)
    let buttons: [(name: String, frame: NSRect, color: NSColor)]
    let quit: NSRect
    let typeBox: NSRect, scrollBox: NSRect

    override init(frame: NSRect) {
        let w = frame.width, h = frame.height
        buttons = [
            ("ALPHA", NSRect(x: 200, y: 330, width: 260, height: 110), NSColor(red: 0.1, green: 0.65, blue: 0.3, alpha: 1)),
            ("BETA", NSRect(x: 560, y: 330, width: 260, height: 110), NSColor(red: 0.15, green: 0.35, blue: 0.9, alpha: 1)),
            ("GAMMA", NSRect(x: 920, y: 330, width: 260, height: 110), NSColor(red: 0.95, green: 0.5, blue: 0.1, alpha: 1)),
        ]
        typeBox = NSRect(x: 200, y: 500, width: 980, height: 130)
        scrollBox = NSRect(x: 200, y: 670, width: 980, height: 130)
        quit = NSRect(x: w - 200, y: h - 90, width: 160, height: 56)
        super.init(frame: frame)
        scroller = ScrollPane(frame: scrollBox.insetBy(dx: 2, dy: 2))
        scroller.documentView = Sheet(frame: NSRect(x: 0, y: 0, width: 2560, height: 3200))
        // An NSScrollView without a scroller on an axis ignores wheel events on that axis, so both exist, as overlay scrollers
        // that hide themselves: invisible in the picture, like most scrolling on a Mac.
        scroller.hasVerticalScroller = true; scroller.hasHorizontalScroller = true
        scroller.scrollerStyle = .overlay; scroller.autohidesScrollers = true
        scroller.verticalScrollElasticity = .none; scroller.horizontalScrollElasticity = .none
        scroller.drawsBackground = true; scroller.backgroundColor = .black
        scroller.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroller.contentView, queue: .main) { [weak scroller] _ in
            guard let b = scroller?.contentView.bounds else { return }
            log(["event": "offset", "x": Double(b.origin.x), "y": Double(b.origin.y)])
        }
        addSubview(scroller)
        delta.frame = NSRect(x: 200, y: 830, width: 200, height: 40)
        delta.target = self; delta.action = #selector(deltaPressed)
        nameField.frame = NSRect(x: 440, y: 836, width: 420, height: 28)
        nameField.placeholderString = "NAME"
        addSubview(delta); addSubview(nameField)
    }

    @objc func deltaPressed() { log(["event": "delta", "field": nameField.stringValue]) }
    required init?(coder: NSCoder) { fatalError() }

    func text(_ s: String, at p: NSPoint, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .white, mono: Bool = false) {
        let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        (s as NSString).draw(at: p, withAttributes: [.font: font, .foregroundColor: color])
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill(); bounds.fill()
        text("OFFLOAD TARGET", at: NSPoint(x: 200, y: 90), size: 56, weight: .bold)
        text("CODE \(code)", at: NSPoint(x: 200, y: 170), size: 44, weight: .semibold, color: NSColor(white: 0.85, alpha: 1))
        let positions = buttons.map { "\($0.name) x=\(Int($0.frame.midX)) y=\(Int($0.frame.midY))" }.joined(separator: "   ")
        if !hidePositions { text(positions, at: NSPoint(x: 200, y: 250), size: 24, color: NSColor(white: 0.75, alpha: 1)) }
        text("Nothing here is real. Click, type and scroll below; the events are being recorded.", at: NSPoint(x: 200, y: 290), size: 20, color: NSColor(white: 0.55, alpha: 1))
        for b in buttons {
            b.color.setFill(); NSBezierPath(roundedRect: b.frame, xRadius: 20, yRadius: 20).fill()
            text(b.name, at: NSPoint(x: b.frame.minX + 70 - CGFloat(b.name.count) * 2, y: b.frame.midY - 24), size: 40, weight: .bold)
        }
        NSColor(white: 0.5, alpha: 1).setStroke(); NSBezierPath(roundedRect: typeBox, xRadius: 12, yRadius: 12).stroke()
        text(typed.isEmpty ? "TYPE HERE" : "TYPED: \(typed)", at: NSPoint(x: typeBox.minX + 20, y: typeBox.minY + 40), size: 32, color: typed.isEmpty ? NSColor(white: 0.5, alpha: 1) : .white, mono: true)
        NSBezierPath(roundedRect: scrollBox, xRadius: 12, yRadius: 12).stroke()
        NSColor(white: 0.3, alpha: 1).setFill(); NSBezierPath(roundedRect: quit, xRadius: 10, yRadius: 10).fill()
        text("QUIT", at: NSPoint(x: quit.minX + 50, y: quit.minY + 12), size: 28, weight: .semibold)
    }

    override func mouseDown(with e: NSEvent) {
        let local = convert(e.locationInWindow, from: nil)
        if quit.contains(local) { log(["event": "quit", "reason": "button"]); NSApp.terminate(nil) }
        let hit = buttons.first { $0.frame.contains(local) }?.name ?? (typeBox.contains(local) ? "typebox" : scrollBox.contains(local) ? "scrollbox" : "background")
        log(["event": "click", "button": hit, "point": topLeft(NSEvent.mouseLocation), "clickCount": e.clickCount])
    }

    override func keyDown(with e: NSEvent) { recordKey(e) }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if e.modifierFlags.contains([.control, .option, .command]), e.charactersIgnoringModifiers?.lowercased() == "q" {
            log(["event": "quit", "reason": "shortcut"]); NSApp.terminate(nil)
        }
        recordKey(e)
        return true     // swallow command shortcuts: nothing here should act on them
    }
    func recordKey(_ e: NSEvent) {
        log(["event": "key", "chars": e.characters ?? "", "plain": e.charactersIgnoringModifiers ?? "", "keyCode": Int(e.keyCode), "modifiers": modifiers(e)])
        if modifiers(e).isEmpty, let c = e.characters, c.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) { typed += c }
    }

    override func scrollWheel(with e: NSEvent) {     // outside the scroll view
        log(["event": "scroll", "dx": Double(e.scrollingDeltaX), "dy": Double(e.scrollingDeltaY), "precise": e.hasPreciseScrollingDeltas, "invertedFromDevice": e.isDirectionInvertedFromDevice, "outside": true, "point": topLeft(NSEvent.mouseLocation)])
    }
}

final class TargetWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: TargetWindow!
    func applicationDidFinishLaunching(_ notification: Notification) {
        let root = Root(frame: NSRect(origin: .zero, size: screen.frame.size))
        window = TargetWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = root
        window.level = .screenSaver
        window.isOpaque = true
        window.backgroundColor = .black
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.setFrame(screen.frame, display: true)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(root)
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { _ in log(["event": "focus", "key": true]) }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { _ in log(["event": "focus", "key": false]) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            log([
                "event": "ready", "pid": ProcessInfo.processInfo.processIdentifier, "code": code,
                "screen": [Double(screen.frame.width), Double(screen.frame.height)], "backingScale": Double(screen.backingScaleFactor),
                "buttons": Dictionary(uniqueKeysWithValues: root.buttons.map { ($0.name, [Double($0.frame.midX), Double($0.frame.midY)]) }),
                "typeBox": [Double(root.typeBox.midX), Double(root.typeBox.midY)], "scrollBox": [Double(root.scrollBox.midX), Double(root.scrollBox.midY)],
                "delta": [Double(root.delta.frame.midX), Double(root.delta.frame.midY)],
            ])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { log(["event": "quit", "reason": "timeout"]); NSApp.terminate(nil) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = Delegate()
app.delegate = delegate
app.run()
