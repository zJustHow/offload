import SwiftUI

/// Shared motion curves and the palette for the animated whole-display glow.
///
/// The `expressive`, `entrance` and `settle` curves come from the CSS of apple.com/apple-intelligence. The colors are
/// the caret's (`Lumen.spectrum`, measured off Spotlight's caret): sky blue up to amber and back down, so the ring
/// closes seamlessly.
public enum IntelligenceStyle {
    public static let hexes: [UInt32] = {
        let up = Lumen.spectrum.map { s -> UInt32 in
            func byte(_ v: CGFloat) -> UInt32 { UInt32((min(max(v, 0), 1) * 255).rounded()) }
            return byte(s.rgb.r) << 16 | byte(s.rgb.g) << 8 | byte(s.rgb.b)
        }
        return up + up.dropFirst().dropLast().reversed()
    }()
    public static let colors: [Color] = hexes.map { Color(hex: $0) }

    /// Expressive ease in/out.
    public static let expressive = Animation.timingCurve(0.66, 0, 0.1, 1, duration: 0.6)
    /// Fast start, long settle: content arriving.
    public static let entrance = Animation.timingCurve(entranceCurve.0, entranceCurve.1, entranceCurve.2, entranceCurve.3, duration: entranceDuration)
    /// `entrance`'s control points and duration, for Core Animation (the display glow's fade).
    static let entranceCurve: (Double, Double, Double, Double) = (0.165, 0.84, 0.44, 1)
    static let entranceDuration: Double = 0.5
    /// Gentle ease for fades.
    public static let settle = Animation.timingCurve(0.28, 0.11, 0.32, 1, duration: 0.4)
    /// Notch opening and morphing: an underdamped spring with a small overshoot (the same response and damping as
    /// Sentient OS's notch).
    public static let notchSpring = Animation.spring(response: 0.52, dampingFraction: 0.72)
    /// Notch closing: a monotonic curve with no bounce. The opening spring's bouncing tail would be cut off when the
    /// panel orders out.
    public static let notchRetract = Animation.timingCurve(0.33, 0, 0.20, 1, duration: 0.50)
    /// Duration of `notchRetract`; the panel waits this long before ordering out. Keep in sync with the curve.
    public static let notchRetractDuration: Double = 0.50
    /// When the closed panel orders out and gives up the keyboard: just after the retract animation ends.
    public static let notchOrderOutDelay = notchRetractDuration + 0.05

    /// The glow's rings, core first: stroke width (× the glow's line width), blur radius, opacity, and place in the fan
    /// (see `turn`). Shared by `IntelligenceGlow` (stills) and `ScreenEdgeGlowLayerView` (the display glow on screen).
    static let glowRings: [(width: CGFloat, blur: CGFloat, opacity: Double, fan: Double)] = [
        (1.0, 0, 1.0, 1.5), (2.0, 3, 0.95, 0.5), (3.2, 9, 0.7, -0.5), (5.0, 20, 0.5, -1.5),
    ]

    /// `turn`'s shared rotation (degrees per second) and the fan's reach per place (degrees), rate (radians per
    /// second) and offset.
    static let turnSpeed: Double = 25, fanReach: Double = 14, fanRate: Double = 0.35, fanOffset: Double = 0.7

    /// Returns the gradient angle, in degrees within one turn, of the ring at place `fan`. The rings share one
    /// rotation of 25°/s and fan out from it, up to 14° per place and back, so each moves at 18–32°/s but they stay
    /// within ±21° of one another: at fixed different speeds they would drift apart without bound, and whenever they
    /// came to sit a third of a turn apart their colors would cancel into gray-green all round.
    ///
    /// Computed in Double and reduced to one turn because the live phase is the clock's seconds since 2001: given the
    /// raw angle (about 2e10°), the renderer, working in Float, sees the gradient's start and end as one number and
    /// paints its first color, sky blue, all the way round.
    static func turn(phase: Double, fan: Double) -> Double {
        (phase * turnSpeed + fan * fanReach * sin(phase * fanRate + fanOffset)).truncatingRemainder(dividingBy: 360)
    }

    /// Seconds after which every stop's drift repeats (stop `i` sways 5 + `i` times a minute), so Core Animation can
    /// loop it.
    static let driftPeriod: Double = 60

    /// Returns the gradient stops for glow layer `layer` at time `phase`. Stops drift by less than half the gap
    /// between neighbors, so they never cross (colors would jump); the first and last share a color so an angular
    /// gradient closes seamlessly.
    public static func gradientStops(phase: Double, layer: Int, hexes: [UInt32] = IntelligenceStyle.hexes) -> [Gradient.Stop] {
        let n = hexes.count
        let amplitude = 0.38 / Double(n)
        var stops: [Gradient.Stop] = [.init(color: Color(hex: hexes[0]), location: 0)]
        for i in 1..<n {
            let sway = 2 * Double.pi * Double(5 + i) / driftPeriod
            let drift = amplitude * sin(phase.truncatingRemainder(dividingBy: driftPeriod) * sway + Double(i) * 2.1 + Double(layer) * 0.9)
            stops.append(.init(color: Color(hex: hexes[i]), location: Double(i) / Double(n) + drift))
        }
        stops.append(.init(color: Color(hex: hexes[0]), location: 1))
        return stops
    }
}

public extension Color {
    /// Creates an sRGB color from a 0xRRGGBB value.
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}
