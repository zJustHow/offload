import XCTest
@testable import OffloadCore

/// Reads the accessibility tree of whatever app is in front, and nothing else: no click, no key, no focus change. It
/// shows what the model would be given, so it is skipped unless asked for:
///
///     OFFLOAD_LIVE_AX=1 swift test --filter AccessibilityLiveTests
final class AccessibilityLiveTests: XCTestCase {
    func testReadsTheFrontWindow() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OFFLOAD_LIVE_AX"] == "1", "set OFFLOAD_LIVE_AX=1 to read the front app's tree")
        try XCTSkipUnless(ComputerPermissions.accessibility, "Accessibility is needed")
        let computer = MacComputerController()
        let started = Date()
        let snapshot = try await computer.uiSnapshot()
        let seconds = Date().timeIntervalSince(started)
        print("--- \(String(format: "%.2f", seconds)) s, \(snapshot.elements.count) elements, \(snapshot.elements.filter { $0.id != nil }.count) controls, \(snapshot.rendered.count) characters\n\(snapshot.rendered)\n---")
        XCTAssertFalse(snapshot.app.isEmpty)
        XCTAssertLessThan(seconds, MacComputerController.readBudget + 2, "reading is bounded")
        if let first = snapshot.elements.first(where: { $0.id != nil }) {
            XCTAssertEqual(computer.elementName(first.id!), first.name, "ids can be looked up again")
        }
    }
}
