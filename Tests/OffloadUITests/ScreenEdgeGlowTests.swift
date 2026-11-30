import AppKit
import SwiftUI
import XCTest
@testable import OffloadUI

/// The whole-display glow: its colors at the live clock's phases, and the display corners it follows.
@MainActor
final class ScreenEdgeGlowTests: XCTestCase {
    /// The live glow's phase is the clock's seconds since 2001 (about 8e8), not the small values previews use. Its
    /// light must still run through the spectrum around the edge at every moment, rather than turn one color all
    /// round: sky blue (the angle lost to Float) or gray-green (layers turned a third of a turn apart). The clock-time
    /// frames span one whole cycle of the layers fanning out and back.
    func testTheGlowKeepsItsColorsAtClockTime() throws {
        let cycle = (0..<8).map { 817_000_000.0 + Double($0) * 2.25 }
        for phase in [2.0, Date().timeIntervalSinceReferenceDate] + cycle {
            let w = 600, h = 390
            let r = ImageRenderer(content: ZStack { Color.black; ScreenEdgeGlowView(visible: true, phase: phase) }.frame(width: CGFloat(w), height: CGFloat(h)))
            r.scale = 1
            let img = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
            // 2 pt in from each edge, on the stroke's core.
            let points = stride(from: 30, to: w - 30, by: 30).flatMap { [($0, 2), ($0, h - 3)] }
                + stride(from: 30, to: h - 30, by: 30).flatMap { [(2, $0), (w - 3, $0)] }
            let hues = points.compactMap { p -> Double? in
                guard let c = img.colorAt(x: p.0, y: p.1)?.usingColorSpace(.sRGB) else { return nil }
                return Lumen.hue(r: c.redComponent, g: c.greenComponent, b: c.blueComponent)
            }
            XCTAssertTrue(hues.contains { (20...70).contains($0) }, "phase \(phase): warm light somewhere on the edge, got \(hues.map { Int($0) })")
            XCTAssertTrue(hues.contains { (180...240).contains($0) }, "phase \(phase): cool light somewhere on the edge, got \(hues.map { Int($0) })")
        }
    }

    /// Each corner is read off the display's outline on its own, and the notch does not count.
    func testCornersAreReadOffTheOutline() {
        let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let notch = CGPath(rect: CGRect(x: 663.5, y: 950, width: 185, height: 32), transform: nil)

        // A shape drawn by SwiftUI (y down), turned into AppKit's coordinates (y up), comes back with its radii.
        let drawn = RectangleCornerRadii(topLeading: 19.5, bottomLeading: 0, bottomTrailing: 6, topTrailing: 12)
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.height)
        let upright = UnevenRoundedRectangle(cornerRadii: drawn, style: .continuous).path(in: bounds).cgPath.copy(using: &flip)!
        let read = ScreenCorners.radii(of: upright.subtracting(notch), in: bounds)
        XCTAssertEqual(read.topLeading, 19.5, accuracy: 0.1)
        XCTAssertEqual(read.topTrailing, 12, accuracy: 0.1)
        XCTAssertEqual(read.bottomTrailing, 6, accuracy: 0.1)
        XCTAssertEqual(read.bottomLeading, 0)

        // A 14-inch MacBook Pro's own outline (`NSScreen.bezelPath`, default scaling): its top corners follow a
        // longer curve than SwiftUI's, which this radius matches to within a quarter point; the bottom is square.
        let mac = CGMutablePath()
        let topLeft: [(CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: 0, y: 947.94), CGPoint(x: -0.07, y: 959.03), CGPoint(x: 0.57, y: 964.43)),
            (CGPoint(x: 1.25, y: 970.05), CGPoint(x: 2.89, y: 973.54), CGPoint(x: 5.67, y: 976.33)),
            (CGPoint(x: 8.46, y: 979.11), CGPoint(x: 11.95, y: 980.76), CGPoint(x: 17.57, y: 981.43)),
            (CGPoint(x: 22.97, y: 982.07), CGPoint(x: 34.06, y: 982), CGPoint(x: 37, y: 982)),
        ]
        func mirrored(_ p: CGPoint) -> CGPoint { CGPoint(x: bounds.maxX - p.x, y: p.y) }
        mac.move(to: CGPoint(x: 0, y: 945))
        for c in topLeft { mac.addCurve(to: c.2, control1: c.0, control2: c.1) }
        mac.addLine(to: mirrored(CGPoint(x: 37, y: 982)))
        for (i, c) in topLeft.enumerated().reversed() {
            let end = i == 0 ? CGPoint(x: 0, y: 945) : topLeft[i - 1].2
            mac.addCurve(to: mirrored(end), control1: mirrored(c.1), control2: mirrored(c.0))
        }
        mac.addLine(to: CGPoint(x: bounds.maxX, y: 0)); mac.addLine(to: .zero); mac.closeSubpath()
        let macRead = ScreenCorners.radii(of: mac.subtracting(notch), in: bounds)
        XCTAssertEqual(macRead.topLeading, 19.45, accuracy: 0.1)
        XCTAssertEqual(macRead.topTrailing, 19.45, accuracy: 0.1)
        XCTAssertEqual(macRead.bottomLeading, 0)
        XCTAssertEqual(macRead.bottomTrailing, 0)
    }

    /// The corners belong to the display, so a right-to-left language must not swap them.
    func testCornersStayPutInRightToLeftLayouts() throws {
        let corners = RectangleCornerRadii(topLeading: 40)
        let view = ZStack { Color.black; ScreenEdgeGlowView(visible: true, phase: 2.0, corners: corners) }
            .frame(width: 300, height: 200).environment(\.layoutDirection, .rightToLeft)
        let r = ImageRenderer(content: view); r.scale = 1
        let img = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        func brightness(_ x: Int, _ y: Int) -> CGFloat {
            let c = img.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
            return c.redComponent + c.greenComponent + c.blueComponent
        }
        XCTAssertLessThan(brightness(1, 1), brightness(298, 1), "the rounded corner is still the top left: the glow leaves its tip dark")
    }
}
