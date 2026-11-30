import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import OffloadUI

/// The display glow as Core Animation draws it (`ScreenEdgeGlowLayerView`), against SwiftUI's still of the same glow
/// (`IntelligenceGlow`): the gradient's direction, the animations' sum, the bands, and the layer tree. A layer mask is
/// not drawn by `CALayer.render(in:)`, so the whole picture was compared on screen instead, against SwiftUI stills at
/// the moment of the screenshot.
@MainActor
final class ScreenEdgeGlowLayerTests: XCTestCase {
    /// The conic gradient runs as SwiftUI's angular gradient does: from the same angle, clockwise. Three colors, so a
    /// mirror image or an offset puts the wrong one on top.
    func testTheConicGradientRunsLikeSwiftUIsAngularGradient() throws {
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 0, 0)]
        let locations: [Double] = [0, 1.0 / 3, 2.0 / 3, 1]
        let size = CGSize(width: 300, height: 200)
        for angle in [0.0, 30, 200] {
            let stops = zip(colors, locations).map { Gradient.Stop(color: Color(.sRGB, red: $0.0.0, green: $0.0.1, blue: $0.0.2), location: $0.1) }
            let r = ImageRenderer(content: Rectangle().fill(AngularGradient(stops: stops, center: .center, angle: .degrees(angle))).frame(width: size.width, height: size.height))
            r.scale = 1
            let swiftUI = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))

            let g = ScreenEdgeGlowLayerView.conic(colors: colors.map { CGColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 1) },
                                                  locations: locations, angle: angle, side: ceil(hypot(size.width, size.height)))
            g.position = CGPoint(x: size.width / 2, y: size.height / 2)
            let host = CALayer()
            host.frame = CGRect(origin: .zero, size: size)
            host.addSublayer(g)
            let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            host.render(in: ctx)
            let coreAnimation = NSBitmapImageRep(cgImage: try XCTUnwrap(ctx.makeImage()))

            // Clockwise on screen from `angle` (bitmap rows run down, as the screen's y does): red, green a third of a
            // turn on, then blue, and red again just before the turn closes.
            for (offset, channel) in [(5.0, 0), (120.0, 1), (240.0, 2), (355.0, 0)] {
                let t = (angle + offset) * .pi / 180
                let x = Int(size.width / 2 + cos(t) * 80), y = Int(size.height / 2 + sin(t) * 80)
                for (name, img) in [("SwiftUI", swiftUI), ("Core Animation", coreAnimation)] {
                    let c = try XCTUnwrap(img.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    let rgb = [c.redComponent, c.greenComponent, c.blueComponent]
                    XCTAssertEqual(rgb.firstIndex(of: rgb.max()!), channel, "\(name) at \(angle)° + \(offset)°: \(rgb)")
                }
            }
        }
    }

    /// On screen the turn is two looping additive rotations and the stops follow a looping keyframe track. Added up
    /// they give `IntelligenceStyle.turn` and `gradientStops` at every moment, at the clock's phase as at a small one.
    func testTheAnimationsAddUpToTheTurnAndTheDrift() throws {
        for now in [2.0, 817_706_550.09] {
            for (i, ring) in IntelligenceStyle.glowRings.enumerated() {
                let a = ScreenEdgeGlowLayerView.animations(layer: i, fan: ring.fan, at: now)
                let spin = try XCTUnwrap(a["spin"] as? CABasicAnimation)
                let swing = try XCTUnwrap(a["swing"] as? CAKeyframeAnimation), drift = try XCTUnwrap(a["drift"] as? CAKeyframeAnimation)
                XCTAssertTrue(spin.isAdditive && swing.isAdditive, "the two rotations add up")
                for tau in stride(from: 0.0, to: 70, by: 1.3) {
                    let degrees = -(value(spin, at: tau) + value(swing, at: tau)) * 180 / .pi
                    let expected = IntelligenceStyle.turn(phase: now + tau, fan: ring.fan)
                    XCTAssertEqual(turnDifference(degrees, expected), 0, accuracy: 0.05, "ring \(i), \(tau) s after \(now)")
                    let stops = track(drift, at: tau), want = ScreenEdgeGlowLayerView.locations(phase: now + tau, layer: i).map(\.doubleValue)
                    for (s, w) in zip(stops, want) { XCTAssertEqual(s, w, accuracy: 0.002, "ring \(i), \(tau) s after \(now)") }
                }
            }
            // The drift repeats exactly, so its loop has no seam.
            for layer in 0..<4 {
                XCTAssertEqual(IntelligenceStyle.gradientStops(phase: now, layer: layer).map(\.location),
                               IntelligenceStyle.gradientStops(phase: now + IntelligenceStyle.driftPeriod, layer: layer).map(\.location))
            }
        }
    }

    /// Each ring's band is the stroke SwiftUI draws for it, blurred alike: every corner of the nine-slice image and its
    /// middle row and column (the straight edges it stretches) against SwiftUI's render, with uneven corners so a
    /// flipped image fails. The middle must lie past each continuous corner's curve, which runs 1.53 radii along the
    /// edge: stretched from inside it, the curve's tail would run on along the whole edge.
    func testEachBandMatchesSwiftUIsBlurredStroke() throws {
        let size = CGSize(width: 600, height: 400), corners = RectangleCornerRadii(topLeading: 40, bottomTrailing: 12)
        let W = Int(size.width), H = Int(size.height)
        for ring in IntelligenceStyle.glowRings {
            let w = ScreenEdgeGlowLayerView.lineWidth * ring.width
            let band = try XCTUnwrap(ScreenEdgeGlowLayerView.mask(size: size, corners: corners, inset: ScreenEdgeGlowLayerView.inset, width: w,
                                                                  sigma: ring.blur, scale: 1))
            let nine = NSBitmapImageRep(cgImage: band.image)
            let r = ImageRenderer(content: UnevenRoundedRectangle(cornerRadii: corners, style: .continuous).strokeBorder(Color.white, lineWidth: w)
                .blur(radius: ring.blur).padding(ScreenEdgeGlowLayerView.inset).frame(width: size.width, height: size.height)
                .environment(\.layoutDirection, .leftToRight))
            r.scale = 1
            let full = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
            let n = nine.pixelsWide, m = (n - 1) / 2
            XCTAssertEqual(nine.pixelsHigh, n)
            var worst = 0.0, edge = 0.0, total = 0.0, count = 0.0
            for y in 0..<n {
                for x in 0..<n {
                    let fx = x < m ? x : x > m ? W - n + x : W / 2, fy = y < m ? y : y > m ? H - n + y : H / 2
                    let d = abs(alpha(nine, x, y) - alpha(full, fx, fy))
                    if x == m || y == m { edge = max(edge, d) } else { worst = max(worst, d) }
                    total += d; count += 1
                }
            }
            XCTAssertLessThan(total / count, 0.01, "ring \(ring.width)×: mean alpha difference")
            // The unblurred core is antialiased a little more softly than by SwiftUI's renderer: a pixel its edge covers
            // a fifth of comes out 0.2 here and 0.1 there, and up to 0.25 against 0.1 on the corners (measured). Blurred,
            // the two agree. Stretched from inside a corner's curve, the edges were 0.27 to 0.38 out.
            XCTAssertLessThan(edge, ring.blur > 0 ? 0.05 : 0.15, "ring \(ring.width)×: the straight edges")
            XCTAssertLessThan(worst, ring.blur > 0 ? 0.1 : 0.3, "ring \(ring.width)×: the corners")
        }
    }

    /// Four masked strips per ring along the edge, each holding a conic gradient that turns and drifts; a still has
    /// the same layers and no animations.
    func testTheLayerTreeIsMaskedStripsAlongTheEdge() {
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for phase in [nil, 2.0] as [Double?] {
            let v = ScreenEdgeGlowLayerView(corners: RectangleCornerRadii(topLeading: 19.5, topTrailing: 19.5), phase: phase)
            v.frame = CGRect(x: 0, y: 0, width: 1512, height: 982)
            v.layout()
            let strips = v.layer?.sublayers ?? []
            XCTAssertEqual(strips.count, 4 * IntelligenceStyle.glowRings.count)
            for s in strips {
                XCTAssertTrue(s.masksToBounds)
                XCTAssertNotNil(s.mask?.contents)
                XCTAssertLessThanOrEqual(min(s.frame.width, s.frame.height), 90, "a strip along the edge, not across the display")
                let g = s.sublayers?.first as? CAGradientLayer
                XCTAssertEqual(g?.type, .conic)
                XCTAssertEqual(Set(g?.animationKeys() ?? []), phase == nil && !reduced ? ["spin", "swing", "drift"] : [])
            }
        }
    }

    /// Showing fades in once; showing again while shown restarts nothing.
    func testShowingTwiceFadesInOnce() {
        let v = ScreenEdgeGlowLayerView()
        XCTAssertFalse(v.isVisible)
        v.setVisible(true)
        XCTAssertTrue(v.isVisible)
        XCTAssertNotNil(v.layer?.animation(forKey: "fade"))
        v.layer?.removeAllAnimations()
        v.setVisible(true)
        XCTAssertNil(v.layer?.animation(forKey: "fade"))
        v.setVisible(false)
        XCTAssertFalse(v.isVisible)
    }

    // MARK: Helpers

    /// The value of a linear, repeating basic animation `tau` seconds after it was added.
    private func value(_ a: CABasicAnimation, at tau: Double) -> Double {
        let from = (a.fromValue as? NSNumber)?.doubleValue ?? 0, to = (a.toValue as? NSNumber)?.doubleValue ?? 0
        return from + (to - from) * local(a, tau) / a.duration
    }

    /// The value of a linear, repeating keyframe animation of numbers, with evenly spaced keyframes.
    private func value(_ a: CAKeyframeAnimation, at tau: Double) -> Double {
        let v = (a.values ?? []).map { ($0 as? NSNumber)?.doubleValue ?? .nan }
        return interpolate(v.count, local(a, tau) / a.duration) { v[$0] }
    }

    /// The same for a keyframe animation of number arrays (gradient locations), element by element.
    private func track(_ a: CAKeyframeAnimation, at tau: Double) -> [Double] {
        let v = (a.values ?? []).map { ($0 as? [NSNumber])?.map(\.doubleValue) ?? [] }
        guard let width = v.first?.count else { return [] }
        return (0..<width).map { j in interpolate(v.count, local(a, tau) / a.duration) { v[$0][j] } }
    }

    private func local(_ a: CAAnimation, _ tau: Double) -> Double { (tau + a.timeOffset).truncatingRemainder(dividingBy: a.duration) }

    private func interpolate(_ count: Int, _ fraction: Double, _ at: (Int) -> Double) -> Double {
        let p = fraction * Double(count - 1), i = min(Int(p), count - 2), f = p - Double(i)
        return at(i) * (1 - f) + at(i + 1) * f
    }

    /// The signed difference of two angles in degrees, within half a turn.
    private func turnDifference(_ a: Double, _ b: Double) -> Double {
        ((a - b).truncatingRemainder(dividingBy: 360) + 540).truncatingRemainder(dividingBy: 360) - 180
    }

    private func alpha(_ img: NSBitmapImageRep, _ x: Int, _ y: Int) -> Double { Double(img.colorAt(x: x, y: y)?.alphaComponent ?? 0) }
}
