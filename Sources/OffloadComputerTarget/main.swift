import AppKit
import WebKit

// Test target for the computer-control tools: an opaque full-screen window that logs every event it receives
// (clicks, keys, scrolls, focus) as a JSON line. The ALPHA/BETA/GAMMA buttons are only drawn, so they are invisible to
// the accessibility tree; the DELTA button and NAME field are real AppKit controls.
//
//   offload-target --log <file> [--code 4821] [--timeout 60] [--hide-positions]
//   offload-target --log <file> --page form|compose|article|<path.html> [--code 4821] [--timeout 60]
//
// With `--page`, the window shows a web page instead (`Pages/`, or any HTML file), in a WKWebView. A script injected
// into the page reports what the page itself receives: clicks with the element hit, keys, focus, scrolling, every
// field's value (polled, because a value set through accessibility need not fire `input`), and whatever the page
// reports with `offload.report(name, data)` (a form submitted, a message sent). Pages mark the elements tests refer
// to with `data-name`, and show this run's code wherever an element has `data-code`.
//
// Because it covers the screen, it quits after the timeout, on the QUIT button (bottom right), or on ⌃⌥⌘Q.
// Logged positions are screen points with a top-left origin (`NSScreen.main.frame` with y flipped), the space a
// screenshot's pixels map to. A page fills the screen at zoom 1, so its CSS pixels are these points too.

var logPath = "target.jsonl", code = "4821", timeout = 60.0, hidePositions = false, page: String?
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    switch args.removeFirst() {
    case "--log": logPath = args.removeFirst()
    case "--code": code = args.removeFirst()
    case "--timeout": timeout = Double(args.removeFirst()) ?? timeout
    case "--hide-positions": hidePositions = true      // hides button coordinates, so they must be found visually
    case "--page": page = args.removeFirst()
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

/// Scrollable grid content; each cell shows its row and column, so a screenshot reveals the scroll position.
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

/// An NSScrollView that logs each wheel event it receives and the resulting content offset.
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
    /// Real AppKit controls that appear in the accessibility tree, unlike the drawn `buttons`.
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
        // An NSScrollView ignores wheel events on an axis without a scroller, so both are enabled as auto-hiding
        // overlay scrollers (invisible in screenshots, as on most Mac views).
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
        return true     // swallows key equivalents so none of them take effect
    }
    func recordKey(_ e: NSEvent) {
        log(["event": "key", "chars": e.characters ?? "", "plain": e.charactersIgnoringModifiers ?? "", "keyCode": Int(e.keyCode), "modifiers": modifiers(e)])
        if modifiers(e).isEmpty, let c = e.characters, c.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) { typed += c }
    }

    override func scrollWheel(with e: NSEvent) {     // wheel events outside the scroll view
        log(["event": "scroll", "dx": Double(e.scrollingDeltaX), "dy": Double(e.scrollingDeltaY), "precise": e.hasPreciseScrollingDeltas, "invertedFromDevice": e.isDirectionInvertedFromDevice, "outside": true, "point": topLeft(NSEvent.mouseLocation)])
    }
}

// MARK: - Web page mode

/// Injected at document start: reports what the page receives, and gives the page `offload.report` and
/// `offload.layout`. `__CODE__` is replaced with this run's code, as a JSON string.
let recorderScript = #"""
(() => {
  const handler = window.webkit?.messageHandlers?.target;
  const post = (o) => { try { handler?.postMessage(o); } catch (_) {} };
  const name = (el) => {
    const n = el?.closest?.('[data-name]');
    if (n) return n.dataset.name;
    if (el?.id) return '#' + el.id;
    return el?.tagName ? el.tagName.toLowerCase() : 'page';
  };
  const mods = (e) => [[e.metaKey, 'command'], [e.shiftKey, 'shift'], [e.altKey, 'option'], [e.ctrlKey, 'control']].filter(m => m[0]).map(m => m[1]);
  addEventListener('click', e => post({event: 'click', element: name(e.target), point: [e.clientX, e.clientY], clickCount: e.detail, trusted: e.isTrusted}), true);
  addEventListener('keydown', e => post({event: 'key', key: e.key, code: e.code, modifiers: mods(e), element: name(e.target)}), true);
  addEventListener('focusin', e => post({event: 'focusin', element: name(e.target)}), true);
  addEventListener('submit', e => post({event: 'submit', element: name(e.target)}), true);
  let scrollQueued = false;
  addEventListener('scroll', () => {
    if (scrollQueued) return;
    scrollQueued = true;
    requestAnimationFrame(() => { scrollQueued = false; post({event: 'scroll', x: scrollX, y: scrollY}); });
  }, true);
  // Every named field's value, keyed by its `name`; a radio group gives its checked value, a checkbox true/false.
  const fields = () => {
    const out = {};
    document.querySelectorAll('input[name], textarea[name], select[name]').forEach(el => {
      if (el.type === 'radio') { if (el.checked) out[el.name] = el.value; else if (!(el.name in out)) out[el.name] = null; }
      else if (el.type === 'checkbox') out[el.name] = el.checked;
      else if (el.type === 'password') out[el.name] = '*'.repeat(el.value.length);
      else out[el.name] = el.value;
    });
    return out;
  };
  let last = '';
  setInterval(() => { const f = fields(); const s = JSON.stringify(f); if (s !== last) { last = s; post({event: 'fields', values: f}); } }, 150);
  window.offload = {
    code: __CODE__,
    fields,
    report: (event, data) => post(Object.assign({}, data || {}, {event})),
    layout: () => {
      const out = {};
      document.querySelectorAll('[data-name]').forEach(el => {
        const r = el.getBoundingClientRect();
        if (r.width && r.height) out[el.dataset.name] = [r.left + r.width / 2, r.top + r.height / 2, r.width, r.height];
      });
      return out;
    },
  };
  document.addEventListener('DOMContentLoaded', () => document.querySelectorAll('[data-code]').forEach(el => { el.textContent = window.offload.code; }));
})();
"""#

/// Resolves `--page`: a bundled page by name, or an HTML file by path.
func pageURL(_ page: String) -> URL? {
    if page.contains("/") || page.hasSuffix(".html") {
        let url = URL(fileURLWithPath: page)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    return Bundle.module.url(forResource: page, withExtension: "html", subdirectory: "Pages")
}

/// Logs the page's messages, and the `ready` event once the page has loaded and laid out.
final class PageRecorder: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    var onLoaded: ((WKWebView) -> Void)?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any] { log(body) }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onLoaded?(webView); onLoaded = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { log(["event": "error", "message": "\(error)"]) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { log(["event": "error", "message": "\(error)"]) }
    /// Keeps the test on this page: links and form posts that would leave it are logged instead.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        if url?.isFileURL == true || url?.scheme == "about" { decisionHandler(.allow); return }
        log(["event": "navigate", "url": url?.absoluteString ?? ""])
        decisionHandler(.cancel)
    }
}

/// The QUIT patch over the page's bottom-right corner. Drawn, so the accessibility tree does not list it.
final class QuitPatch: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.3, alpha: 1).setFill(); NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        ("QUIT" as NSString).draw(at: NSPoint(x: 24, y: 9), withAttributes: [.font: NSFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: NSColor.white])
    }
    override func mouseDown(with event: NSEvent) { log(["event": "quit", "reason": "button"]); NSApp.terminate(nil) }
}

/// Standard editing shortcuts (⌘A, ⌘C, ⌘V, ⌘X, ⌘Z), which a web view only gets through a menu, as in a browser.
func editMenu() -> NSMenu {
    let bar = NSMenu()
    let appItem = NSMenuItem(); appItem.submenu = NSMenu(); bar.addItem(appItem)
    let edit = NSMenu(title: "Edit")
    for (title, action, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
        edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
    }
    let editItem = NSMenuItem(); editItem.submenu = edit; bar.addItem(editItem)
    return bar
}

// MARK: - Window

final class TargetWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: TargetWindow!
    let recorder = PageRecorder()

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = TargetWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = "Offload Target"
        window.level = .screenSaver
        window.isOpaque = true
        window.backgroundColor = .black
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let base: [String: Any] = [
            "event": "ready", "pid": ProcessInfo.processInfo.processIdentifier, "code": code,
            "screen": [Double(screen.frame.width), Double(screen.frame.height)], "backingScale": Double(screen.backingScaleFactor),
        ]
        if let page { showPage(page, ready: base) } else { showDrawn(ready: base) }
        window.setFrame(screen.frame, display: true)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { _ in log(["event": "focus", "key": true]) }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { _ in log(["event": "focus", "key": false]) }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { log(["event": "quit", "reason": "timeout"]); NSApp.terminate(nil) }
    }

    func showDrawn(ready base: [String: Any]) {
        let root = Root(frame: NSRect(origin: .zero, size: screen.frame.size))
        window.contentView = root
        window.makeFirstResponder(root)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            log(base.merging([
                "buttons": Dictionary(uniqueKeysWithValues: root.buttons.map { ($0.name, [Double($0.frame.midX), Double($0.frame.midY)]) }),
                "typeBox": [Double(root.typeBox.midX), Double(root.typeBox.midY)], "scrollBox": [Double(root.scrollBox.midX), Double(root.scrollBox.midY)],
                "delta": [Double(root.delta.frame.midX), Double(root.delta.frame.midY)],
            ]) { $1 })
        }
    }

    func showPage(_ page: String, ready base: [String: Any]) {
        guard let url = pageURL(page) else {
            FileHandle.standardError.write(Data("offload-target: no page named \(page)\n".utf8))
            log(["event": "error", "message": "no page named \(page)"]); exit(2)
        }
        let codeJSON = (try? JSONSerialization.data(withJSONObject: code, options: [.fragmentsAllowed])).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        let config = WKWebViewConfiguration()
        config.userContentController.add(recorder, name: "target")
        config.userContentController.addUserScript(WKUserScript(source: recorderScript.replacingOccurrences(of: "__CODE__", with: codeJSON), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.websiteDataStore = .nonPersistent()      // nothing a page stores outlives the run
        let web = WKWebView(frame: NSRect(origin: .zero, size: screen.frame.size), configuration: config)
        web.navigationDelegate = recorder
        web.autoresizingMask = [.width, .height]
        let container = NSView(frame: web.frame)
        container.addSubview(web)
        // Bottom right (the container is not flipped), clear of the page's header, where the code is shown.
        let quit = QuitPatch(frame: NSRect(x: screen.frame.width - 136, y: 16, width: 104, height: 38))
        quit.autoresizingMask = [.minXMargin, .maxYMargin]
        container.addSubview(quit)
        window.contentView = container
        window.makeFirstResponder(web)
        NSApp.mainMenu = editMenu()

        // The real input as the window gets it, before the page does: where the mouse went down, and the quit shortcut.
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { e in
            log(["event": "mouse", "point": topLeft(NSEvent.mouseLocation), "clickCount": e.clickCount, "right": e.type == .rightMouseDown])
            return e
        }
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { e in
            if e.modifierFlags.contains([.control, .option, .command]), e.charactersIgnoringModifiers?.lowercased() == "q" {
                log(["event": "quit", "reason": "shortcut"]); NSApp.terminate(nil)
            }
            return e
        }

        recorder.onLoaded = { web in
            // Waits a moment for layout and fonts, so the positions match what a screenshot shows.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                web.evaluateJavaScript("[document.title, offload.layout()]") { value, _ in
                    let pair = value as? [Any] ?? []
                    log(base.merging(["page": page, "title": pair.first as? String ?? "", "elements": pair.count > 1 ? pair[1] : [:]]) { $1 })
                }
            }
        }
        web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = Delegate()
app.delegate = delegate
app.run()
