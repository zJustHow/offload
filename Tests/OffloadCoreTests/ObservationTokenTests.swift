import XCTest
@testable import OffloadCore

/// What one look at the screen costs, offline: hand-built windows go through the real `ui_tree` and `screenshot`
/// tools, and both results are priced with `ObservationTokens`' estimate (text by characters, a picture by its size).
/// `ObservationTokenLiveTests` measures the same on real windows with real models, and calibrated the estimate.
final class ObservationTokenTests: XCTestCase {
    /// The development Mac's display (14-inch MacBook Pro), in points.
    static let display = MacComputerController.captureSize(width: 1512, height: 982)

    func testScreenshotSizeFollowsTheDisplay() {
        XCTAssertTrue(MacComputerController.captureSize(width: 1512, height: 982) == (1512, 982), "displays within the long edge are captured 1:1")
        XCTAssertTrue(MacComputerController.captureSize(width: 1728, height: 1117) == (1568, 1013))
        XCTAssertTrue(MacComputerController.captureSize(width: 2560, height: 1440) == (1568, 882), "larger displays are scaled to the long edge")
    }

    func testDocumentedImagePrice() {
        // Anthropic's published examples.
        XCTAssertEqual(ObservationTokens.documentedImageTokens(CGSize(width: 200, height: 200)), 54)
        XCTAssertEqual(ObservationTokens.documentedImageTokens(CGSize(width: 1000, height: 1000)), 1334)
        XCTAssertEqual(ObservationTokens.documentedImageTokens(CGSize(width: 1092, height: 1092)), 1590)
        XCTAssertEqual(ObservationTokens.documentedImageTokens(CGSize(width: 1512, height: 982)), 1600, "a full screenshot is at the cap")
    }

    func testTypicalWindowsCostAFractionOfAScreenshot() async throws {
        for (name, window) in [("mail compose", Self.compose), ("settings", Self.settings), ("web form", Self.form)] {
            let look = try await Self.look(at: UITreeBuilder.build(app: "App", window: window))
            let tree = ObservationTokens.estimate(look.tree), shot = ObservationTokens.estimate(look.screenshot)
            print("\(name): ui_tree \(tree) tokens (\(look.tree.text.count) characters), screenshot \(shot)")
            XCTAssertNil(look.tree.image, "\(name) lists controls, so no picture is attached")
            XCTAssertLessThan(Double(tree), 0.5 * Double(shot), "\(name): the tree costs under half a screenshot")
        }
    }

    func testTheCapsBoundTheTreeOfAHugeWindow() async throws {
        // 400 controls, each with a long label and value: far more than any window lists.
        let long = String(repeating: "word ", count: 60)
        let rows = (0..<400).map { i in
            RawUINode(role: "AXTextField", title: "\(i) \(long)", value: long, frame: CGRect(x: 100, y: 10 + i * 2, width: 300, height: 20))
        }
        let snapshot = UITreeBuilder.build(app: "App", window: RawUINode(role: "AXWindow", title: "Huge", frame: CGRect(x: 0, y: 0, width: 1512, height: 982), children: rows))
        XCTAssertEqual(snapshot.elements.count, UITreeBuilder.maxElements)
        let look = try await Self.look(at: snapshot)
        let tree = ObservationTokens.estimate(look.tree), shot = ObservationTokens.estimate(look.screenshot)
        print("worst case: ui_tree \(tree) tokens (\(look.tree.text.count) characters), screenshot \(shot)")
        // Each entry is at most a label and a value at their caps, plus id, role, states and position.
        let perEntry = UITreeBuilder.maxLabel + UITreeBuilder.maxValue + 64
        XCTAssertLessThanOrEqual(look.tree.text.count, UITreeBuilder.maxElements * perEntry + 400, "the element, label and value caps bound one look")
        XCTAssertGreaterThan(tree, shot, "at the caps the tree costs more than a screenshot: the saving holds for ordinary windows, not every window")
    }

    func testAWindowWithoutControlsCostsAScreenshot() async throws {
        let empty = UITreeBuilder.build(app: "Chess", window: RawUINode(role: "AXWindow", title: "Chess", frame: CGRect(x: 0, y: 0, width: 1512, height: 982)))
        let look = try await Self.look(at: empty)
        XCTAssertNotNil(look.tree.image, "ui_tree falls back to a screenshot")
        XCTAssertGreaterThanOrEqual(ObservationTokens.estimate(look.tree), ObservationTokens.estimate(look.screenshot))
    }

    // MARK: Helpers

    /// Runs the real `ui_tree` and `screenshot` tools against `tree` and a screenshot the size of the display.
    static func look(at tree: UISnapshot) async throws -> (tree: Observation, screenshot: Observation) {
        let store = try T.store()
        let memory = MemoryService(store: store, searcher: HybridSearcher(store: store, embedder: HashingEmbedder()))
        let computer = SizedScreen(tree: tree, size: CGSize(width: display.width, height: display.height))
        let tools = ComputerTools.make(computer: computer, memory: memory, vision: true)
        func run(_ name: String) async throws -> Observation { Observation(try await tools.first { $0.spec.name == name }!.execute([:])) }
        return (try await run("ui_tree"), try await run("screenshot"))
    }

    /// A computer whose screen is a stand-in picture of `size` and whose front window is `tree`.
    final class SizedScreen: ComputerController, @unchecked Sendable {
        let tree: UISnapshot
        let shot: Data
        init(tree: UISnapshot, size: CGSize) { self.tree = tree; shot = ObservationTokens.standIn(size) }
        func screenshot() async throws -> Data { shot }
        func uiSnapshot() async throws -> UISnapshot { tree }
        func elementName(_ id: Int) -> String? { tree.element(id)?.name }
        func focusedControl() -> FocusedControl? { nil }
        func click(x: Int, y: Int, double: Bool) async throws {}
        func type(_ text: String) async throws {}
        func key(_ combo: String) async throws {}
        func scroll(dx: Int, dy: Int) async throws {}
        func openApp(_ name: String) async throws {}
        func openURL(_ url: URL) async throws {}
        func openFile(path: String) async throws {}
    }

    // MARK: Windows

    static func node(_ role: String, _ title: String? = nil, value: String? = nil, subrole: String? = nil, placeholder: String? = nil,
                     at y: Int, x: Int = 200, width: Int = 240, children: [RawUINode] = []) -> RawUINode {
        RawUINode(role: role, subrole: subrole, title: title, value: value, placeholder: placeholder,
                  frame: CGRect(x: x, y: y, width: width, height: 22), children: children)
    }

    static func window(_ title: String, _ children: [RawUINode]) -> RawUINode {
        let chrome = [node("AXButton", subrole: "AXCloseButton", at: 6, x: 8, width: 14), node("AXButton", subrole: "AXMinimizeButton", at: 6, x: 28, width: 14),
                      node("AXButton", subrole: "AXZoomButton", at: 6, x: 48, width: 14)]
        return RawUINode(role: "AXWindow", title: title, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), children: chrome + children)
    }

    /// A mail compose window: toolbar, address fields, subject, body.
    static let compose = window("Re: Lease renewal", [
        RawUINode(role: "AXToolbar", frame: CGRect(x: 0, y: 30, width: 1512, height: 40), children: ["Send", "Attach", "Format", "Insert photo", "Emoji", "Show headers"].enumerated().map {
            node("AXButton", $0.element, at: 38, x: 300 + $0.offset * 60, width: 40)
        }),
        node("AXStaticText", value: "To:", at: 90, x: 20, width: 40), node("AXTextField", "To", value: "alex.chen@example.com", at: 90),
        node("AXStaticText", value: "Cc:", at: 120, x: 20, width: 40), node("AXTextField", "Cc", at: 120),
        node("AXStaticText", value: "Subject:", at: 150, x: 20, width: 60), node("AXTextField", "Subject", value: "Re: Lease renewal", at: 150),
        node("AXPopUpButton", "From", value: "Me <me@example.com>", at: 180),
        node("AXTextArea", "Message body", value: "Hi Alex, thanks for sending the renewal terms. The new rent of $2,150 works for me, and I can sign by Friday.", at: 220, width: 900),
    ])

    /// A settings pane: a sidebar of sections and a group of switches and choices.
    static let settings = window("Notifications", [
        RawUINode(role: "AXOutline", frame: CGRect(x: 0, y: 40, width: 220, height: 900), children: ["Wi-Fi", "Bluetooth", "Network", "Notifications", "Sound", "Focus",
            "Screen Time", "General", "Appearance", "Accessibility", "Control Centre", "Siri", "Privacy & Security", "Desktop & Dock", "Displays", "Wallpaper",
            "Battery", "Lock Screen", "Touch ID & Password", "Users & Groups"].enumerated().map {
            node("AXRow", at: 50 + $0.offset * 28, x: 10, width: 200, children: [node("AXStaticText", value: $0.element, at: 50 + $0.offset * 28, x: 40, width: 160)])
        }),
        node("AXHeading", "Notifications", at: 50, x: 260),
        node("AXCheckBox", "Show previews", value: "1", subrole: "AXSwitch", at: 100, x: 900, width: 40),
        node("AXPopUpButton", "Show previews when", value: "When Unlocked", at: 130, x: 900),
        node("AXCheckBox", "Allow notifications when the display is sleeping", value: "0", subrole: "AXSwitch", at: 160, x: 900, width: 40),
        node("AXCheckBox", "Allow notifications when the screen is locked", value: "1", subrole: "AXSwitch", at: 190, x: 900, width: 40),
        node("AXCheckBox", "Allow notifications when mirroring or sharing the display", value: "0", subrole: "AXSwitch", at: 220, x: 900, width: 40),
        node("AXHeading", "Application Notifications", at: 260, x: 260),
        RawUINode(role: "AXList", frame: CGRect(x: 260, y: 290, width: 1000, height: 600), children: ["Calendar", "FaceTime", "Mail", "Messages", "Notes", "Reminders", "Safari", "Slack"].enumerated().map {
            node("AXButton", $0.element, at: 300 + $0.offset * 40, x: 280, width: 900, children: [node("AXStaticText", value: "Banners, Sounds, Badges", at: 300 + $0.offset * 40, x: 330)])
        }),
    ])

    /// A web form in a browser: headings, labelled fields, choices, links.
    static let form = window("Apartment application", [
        node("AXTextField", "Address and search bar", value: "https://apply.example.com/application", at: 40, x: 400, width: 700),
        RawUINode(role: "AXWebArea", frame: CGRect(x: 0, y: 80, width: 1512, height: 900), children: [
            node("AXHeading", value: "1", at: 100, children: [node("AXStaticText", value: "Rental application", at: 100)]),
            node("AXStaticText", value: "Fields marked * are required.", at: 130),
        ] + ["Full name *", "Email *", "Phone", "Current address *", "Move-in date *", "Monthly income", "Employer", "Number of occupants"].enumerated().map {
            node("AXTextField", placeholder: $0.element, at: 170 + $0.offset * 40)
        } + [
            node("AXCheckBox", "I have pets", value: "0", at: 500), node("AXCheckBox", "I agree to a background check *", value: "0", at: 530),
            node("AXRadioButton", "Lease 12 months", value: "1", at: 570), node("AXRadioButton", "Lease 6 months", value: "0", at: 600),
            node("AXButton", "Submit application", at: 650),
            node("AXLink", at: 700, children: [node("AXStaticText", value: "Privacy policy", at: 700)]),
            node("AXLink", at: 700, x: 400, children: [node("AXStaticText", value: "Contact the landlord", at: 700, x: 400)]),
        ]),
    ])
}
