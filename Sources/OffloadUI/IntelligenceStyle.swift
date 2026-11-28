import SwiftUI

/// The visual language shared by every surface: a black, white and gray "light" palette and the
/// motion curves Apple's own pages use. There is deliberately no hue anywhere in the app.
///
/// Provenance, stated plainly. The *easing curves* below are read from the CSS of
/// apple.com/apple-intelligence (`cubic-bezier(0.66,0,0.1,1)`, `(0.165,0.84,0.44,1)`,
/// `(0.28,0.11,0.32,1)`). The grays are our own choice (the app is monochrome, in the manner of Apple's new Siri), seven
/// values of different brightness so the glow and orb still have light and shade to drift through.
public enum IntelligenceStyle {
    public static let hexes: [UInt32] = [0xFFFFFF, 0xCFCFCF, 0xEDEDED, 0xA6A6A6, 0xF6F6F6, 0xBDBDBD, 0xDDDDDD]
    public static let colors: [Color] = hexes.map { Color(hex: $0) }

    /// Expressive ease in/out: surfaces growing out of the notch.
    public static let expressive = Animation.timingCurve(0.66, 0, 0.1, 1, duration: 0.6)
    /// Fast-out, long settle: content arriving.
    public static let entrance = Animation.timingCurve(0.165, 0.84, 0.44, 1, duration: 0.5)
    /// Gentle ease for fades.
    public static let settle = Animation.timingCurve(0.28, 0.11, 0.32, 1, duration: 0.4)
    /// The notch opening and morphing between states: an underdamped spring, so it swells out of the
    /// hardware cutout with a small overshoot. (Sentient OS's notch uses the same response and damping.)
    public static let notchSpring = Animation.spring(response: 0.52, dampingFraction: 0.72)
    /// The notch closing: a bounded, monotonic curve with no bounce. Reusing the opening spring leaves a
    /// bouncing tail that gets cut off when the panel orders out; this one ends cleanly, inside the cutout.
    public static let notchRetract = Animation.timingCurve(0.33, 0, 0.20, 1, duration: 0.50)
    /// How long `notchRetract` runs: the panel waits this long before it orders out.
    public static let notchRetractDuration: Double = 0.50

    /// Gradient stops for one glow layer at a moment in time. Colors keep their order; only their
    /// positions drift, by less than half the gap between neighbours, so the stops never cross
    /// (crossing would make colors jump) and the first and last stop share a color so the sweep
    /// closes into a seamless ring.
    public static func gradientStops(phase: Double, layer: Int, hexes: [UInt32] = IntelligenceStyle.hexes) -> [Gradient.Stop] {
        let n = hexes.count
        let amplitude = 0.38 / Double(n)
        var stops: [Gradient.Stop] = [.init(color: Color(hex: hexes[0]), location: 0)]
        for i in 1..<n {
            let drift = amplitude * sin(phase * (0.55 + 0.11 * Double(i)) + Double(i) * 2.1 + Double(layer) * 0.9)
            stops.append(.init(color: Color(hex: hexes[i]), location: Double(i) / Double(n) + drift))
        }
        stops.append(.init(color: Color(hex: hexes[0]), location: 1))
        return stops
    }
}

public extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}
