import CoreGraphics
import XCTest
@testable import OffloadCore

/// Rendering the accessibility tree for the model, from hand-built raw trees (no real app needed).
final class UITreeTests: XCTestCase {
    func n(_ role: String, _ title: String? = nil, subrole: String? = nil, value: String? = nil, description: String? = nil, placeholder: String? = nil,
           enabled: Bool = true, focused: Bool = false, frame: CGRect? = CGRect(x: 10, y: 10, width: 20, height: 20), _ children: [RawUINode] = []) -> RawUINode {
        RawUINode(role: role, subrole: subrole, title: title, description: description, value: value, placeholder: placeholder,
                  enabled: enabled, focused: focused, frame: frame, children: children)
    }
    /// A container node: children only, no title.
    func g(_ role: String, frame: CGRect? = CGRect(x: 0, y: 0, width: 1000, height: 800), _ children: [RawUINode]) -> RawUINode {
        RawUINode(role: role, frame: frame, children: children)
    }
    let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
    func window(_ children: [RawUINode]) -> RawUINode { n("AXWindow", "Inbox", frame: screen, children) }

    func testControlsAreNumberedContainersDroppedAndTextKept() {
        let tree = UITreeBuilder.build(app: "Mail", window: window([
            g("AXToolbar", frame: CGRect(x: 0, y: 0, width: 1000, height: 50), [
                n("AXButton", "Reply"), n("AXButton", description: "Delete", enabled: false),
            ]),
            g("AXGroup", [n("AXHeading", value: "Today"), n("AXStaticText", value: "Lunch at noon?")]),
            n("AXTextField", subrole: "AXSearchField", placeholder: "Search", focused: true),
        ]))
        XCTAssertEqual(tree.elements.map(\.name), ["button \"Reply\"", "button \"Delete\"", "heading \"Today\"", "text \"Lunch at noon?\"", "search field \"Search\""])
        XCTAssertEqual(tree.elements.compactMap(\.id), [1, 2, 3], "only controls get ids, in reading order")
        XCTAssertTrue(tree.isUsable)
        XCTAssertEqual(tree.rendered, """
            Mail — window "Inbox"
            [1] button "Reply" @20,20
            [2] button "Delete" (disabled) @20,20
            heading "Today"
            text "Lunch at noon?"
            [3] search field "Search" (focused) @20,20
            """)
    }

    func testAFocusedControlIsNamedLikeTheTreeNamesIt() {
        XCTAssertEqual(UITreeBuilder.name(of: n("AXComboBox", description: "Expected graduation")), #"combo box "Expected graduation""#)
        XCTAssertEqual(UITreeBuilder.name(of: n("AXTextField", placeholder: "Write a message")), #"text field "Write a message""#)
        XCTAssertEqual(UITreeBuilder.name(of: n("AXTextField", subrole: "AXSearchField")), "search field")
        XCTAssertEqual(UITreeBuilder.name(of: n("AXWebArea")), "AXWebArea", "an unlisted role keeps its raw name")
    }

    func testALinkOrRowIsNamedByItsWordsWhichAreNotListedAgain() {
        let tree = UITreeBuilder.build(app: "Safari", window: window([
            g("AXWebArea", [
                g("AXLink", [n("AXStaticText", value: "Pricing")]),
                g("AXRow", [g("AXCell", [n("AXStaticText", value: "Alvarez")]), g("AXCell", [n("AXStaticText", value: "Rent due")]),
                            g("AXCell", [n("AXCheckBox", "Flag", value: "1")])]),
            ]),
        ]))
        XCTAssertEqual(tree.elements.map(\.name), ["link \"Pricing\"", "row \"Alvarez Rent due\"", "checkbox \"Flag\""])
        XCTAssertTrue(tree.elements[2].selected, "a ticked checkbox reads as selected")
        XCTAssertNil(tree.elements[2].value)
    }

    func testPasswordsAreNeverReadOut() {
        let tree = UITreeBuilder.build(app: "Bank", window: window([
            n("AXTextField", "Username", value: "maria"), n("AXTextField", "Password", subrole: "AXSecureTextField", value: "hunter2"),
        ]))
        XCTAssertEqual(tree.elements[0].value, "maria")
        XCTAssertEqual(tree.elements[1].role, "password field")
        XCTAssertNil(tree.elements[1].value)
        XCTAssertFalse(tree.rendered.contains("hunter2"))
    }

    func testWhatIsScrolledOutOfViewOrHasNoSizeIsLeftOut() {
        let tree = UITreeBuilder.build(app: "Notes", window: window([
            g("AXScrollArea", frame: CGRect(x: 0, y: 100, width: 500, height: 200), [
                n("AXButton", "Visible", frame: CGRect(x: 10, y: 150, width: 50, height: 20)),
                n("AXButton", "Scrolled away", frame: CGRect(x: 10, y: 900, width: 50, height: 20)),
                g("AXScrollBar", frame: CGRect(x: 490, y: 100, width: 10, height: 200), [n("AXButton", frame: CGRect(x: 490, y: 150, width: 10, height: 20))]),
            ]),
            n("AXButton", "Collapsed", frame: CGRect(x: 10, y: 10, width: 0, height: 0)),
            n("AXButton", "Off the window", frame: CGRect(x: 2000, y: 10, width: 40, height: 20)),
        ]))
        XCTAssertEqual(tree.elements.map(\.label), ["Visible"])
    }

    func testALongListIsCutAndSaysSo() {
        let tree = UITreeBuilder.build(app: "Finder", window: window((1...10).map { n("AXButton", "B\($0)") }), maxElements: 4)
        XCTAssertEqual(tree.elements.count, 4)
        XCTAssertEqual(tree.omitted, 6)
        XCTAssertTrue(tree.rendered.hasSuffix("(6 more not listed; take a screenshot to see the rest)"))
    }

    /// WebKit gives a heading its level as its value and its words as child text (seen on the mock pages).
    func testAWebHeadingIsNamedByItsWordsNotItsLevel() {
        let tree = UITreeBuilder.build(app: "Safari", window: window([
            g("AXWebArea", [
                n("AXHeading", value: "2", [n("AXStaticText", value: "Before you start")]),
                n("AXHeading", "Travel policy", value: "1"),
                n("AXStaticText", value: "Requests are processed weekly."),
            ]),
        ]))
        XCTAssertEqual(tree.elements.map(\.name), ["heading \"Before you start\"", "heading \"Travel policy\"", "text \"Requests are processed weekly.\""])
    }

    /// WebKit lists a form label's words twice, as text beside the field and as the field's title; a heading's words
    /// come as its title and again as child text (seen on the mock pages, where it was a fifth of the tree).
    func testTextThatRepeatsTheEntryBesideItIsNotListedAgain() {
        let tree = UITreeBuilder.build(app: "Safari", window: window([
            g("AXWebArea", [
                n("AXHeading", "Request a trip", value: "1", [n("AXStaticText", value: "Request a trip")]),
                g("AXGroup", [n("AXStaticText", value: "Full name"), n("AXTextField", "Full name")]),
                g("AXGroup", [n("AXStaticText", value: "To:"), n("AXTextField", "to")]),
                n("AXStaticText", value: "Destination"),
                n("AXRadioButton", "Berlin", value: "0"), n("AXStaticText", value: "Berlin"),
                n("AXButton", "Reply"), n("AXStaticText", value: "Lunch at noon?"), n("AXStaticText", value: "Reply"),
            ]),
        ]))
        XCTAssertEqual(tree.elements.map(\.name), ["heading \"Request a trip\"", "text field \"Full name\"", "text field \"to\"", "text \"Destination\"",
                                                   "radio button \"Berlin\"", "button \"Reply\"", "text \"Lunch at noon?\"", "text \"Reply\""],
                       "only a repeat right beside its entry goes; a caption of its own and a repeat further on stay")
        XCTAssertEqual(tree.elements.compactMap(\.id), [1, 2, 3, 4])
    }

    func testARepeatDoesNotTakeAPlaceUnderTheCap() {
        let tree = UITreeBuilder.build(app: "A", window: window([n("AXStaticText", value: "Name"), n("AXTextField", "Name"), n("AXButton", "Go")]), maxElements: 2)
        XCTAssertEqual(tree.elements.map(\.name), ["text field \"Name\"", "button \"Go\""])
        XCTAssertEqual(tree.omitted, 0)
    }

    func testAnAppThatDrawsItsOwnInterfaceAsksForAScreenshot() {
        let tree = UITreeBuilder.build(app: "Game", window: window([g("AXGroup", [n("AXStaticText", value: "Score 10")])]))
        XCTAssertFalse(tree.isUsable)
        XCTAssertTrue(tree.rendered.contains("take a screenshot instead"))
    }

    func testPositionsAreInScreenshotPixelsAndAbsentOffTheDisplay() {
        let tree = UITreeBuilder.build(app: "A", window: window([n("AXButton", "Half", frame: CGRect(x: 100, y: 200, width: 40, height: 20))]),
                                       toPixels: { p in p.x < 500 ? CGPoint(x: p.x / 2, y: p.y / 2) : nil })
        XCTAssertEqual(tree.elements[0].center, CGPoint(x: 60, y: 105))
        let off = UITreeBuilder.build(app: "A", window: window([n("AXButton", "Far", frame: CGRect(x: 600, y: 10, width: 40, height: 20))]),
                                      toPixels: { p in p.x < 500 ? p : nil })
        XCTAssertNil(off.elements[0].center)
        XCTAssertEqual(off.rendered, "A — window \"Inbox\"\n[1] button \"Far\"")
    }
}
