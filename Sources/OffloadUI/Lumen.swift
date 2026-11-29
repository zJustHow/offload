import SwiftUI

/// The caret light, measured off Spotlight's caret: a white core whose glow runs top to bottom through sky blue, cyan,
/// mint and pale yellow to amber. Used by the text caret (`GlowCaretView`) and by elements that mean "the assistant
/// is working": the breathing dot, the shimmer's lit letters, and Offload's mark. These are the interface's only hues;
/// keep them pale and off buttons, cards and body text.
public enum Lumen {
    public typealias RGB = (r: CGFloat, g: CGFloat, b: CGFloat)
    /// One color of the light. `t` is the height on the lit object: 0 at its top, 1 at its bottom; the glow above and
    /// below takes the end colors.
    public typealias Stop = (t: CGFloat, rgb: RGB)

    /// The light's colors, top to bottom, read off a screenshot of Spotlight's caret (each pixel's offset from the
    /// background, scaled to full brightness).
    public static let spectrum: [Stop] = [
        (-0.10, (0.50, 0.72, 1.00)),   // sky blue, above the bar
        (0.10, (0.64, 0.88, 1.00)),    // cyan
        (0.30, (0.78, 1.00, 0.97)),    // aqua
        (0.46, (0.86, 1.00, 0.86)),    // mint
        (0.62, (0.97, 1.00, 0.76)),    // pale yellow
        (0.78, (1.00, 0.93, 0.68)),    // warm yellow
        (1.02, (1.00, 0.81, 0.57)),    // amber, below the bar
    ]

    /// Returns the light's color at height `t` on the lit object.
    public static func rgb(at t: CGFloat) -> RGB {
        guard let first = spectrum.first, let last = spectrum.last else { return (1, 1, 1) }
        if t <= first.t { return first.rgb }
        if t >= last.t { return last.rgb }
        let i = spectrum.firstIndex { $0.t > t }!
        let a = spectrum[i - 1], b = spectrum[i], f = (t - a.t) / (b.t - a.t)
        return (a.rgb.r + (b.rgb.r - a.rgb.r) * f, a.rgb.g + (b.rgb.g - a.rgb.g) * f, a.rgb.b + (b.rgb.b - a.rgb.b) * f)
    }

    /// Returns the spectrum as a top-to-bottom gradient for a frame that extends `pad` above and below an object of
    /// height `height`, so the colors land where they do on the caret.
    static func gradient(height: CGFloat, pad: CGFloat) -> LinearGradient {
        let total = max(height + 2 * pad, 1)
        let stops = spectrum.map { s in
            Gradient.Stop(color: Color(.sRGB, red: s.rgb.r, green: s.rgb.g, blue: s.rgb.b), location: min(max((pad + s.t * height) / total, 0), 1))
        }
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }

    /// The glow's falloff, also measured off Spotlight's caret: a tight bloom plus a wide halo. Each pair is a weight
    /// and a width, as a fraction of the lit object's height; a pixel `u` outside the object gets
    /// `weight * exp(-(u / width)²)`.
    static let falloff: [(weight: CGFloat, width: CGFloat)] = [(0.58, 0.10), (0.42, 0.28)]

    /// Allowed hue ranges in degrees: amber to pale yellow, and cyan to sky blue. Pixel tests flag any other tint as
    /// stray.
    static let hueRanges: [ClosedRange<Double>] = [20...70, 180...240]

    /// Returns the hue of an sRGB color in degrees, or nil for grays.
    static func hue(r: CGFloat, g: CGFloat, b: CGFloat) -> Double? {
        let mx = max(r, g, b), mn = min(r, g, b), d = Double(mx - mn)
        guard d > 0.0001 else { return nil }
        var h: Double
        if mx == r { h = Double(g - b) / d } else if mx == g { h = 2 + Double(b - r) / d } else { h = 4 + Double(r - g) / d }
        h *= 60
        return h < 0 ? h + 360 : h
    }

    /// Maximum allowed saturation, (max - min) / max. Sky blue, the strongest, is 0.50; fading over black keeps the
    /// ratio (up to 8-bit rounding in faint pixels) and over gray lowers it. Saturated accents (system blue: 0.79) fail
    /// even with a nearby hue.
    static let maxSaturation: Double = 0.70

    /// Between the two ranges the light passes through pale aqua and mint (aqua, the strongest, is 0.22), so any hue
    /// there is allowed up to this saturation. A visible green still fails.
    static let blendSaturation: Double = 0.24

    /// Returns whether a pixel's color is gray or within the light's hue and saturation limits.
    static func allows(r: CGFloat, g: CGFloat, b: CGFloat) -> Bool {
        guard let h = hue(r: r, g: g, b: b) else { return true }
        let mx = max(r, g, b), saturation = Double((mx - min(r, g, b)) / mx)
        if saturation <= blendSaturation, hueRanges[0].lowerBound...hueRanges[1].upperBound ~= h { return true }
        return saturation <= maxSaturation && hueRanges.contains { $0.contains(h) }
    }
}

/// A `Lumen` glow following the view's shape, colored like the caret's: sky blue above, through mint, to amber below,
/// with a tight white bloom at the edge. `radius` sets the spread; `intensity` (0...1) scales the opacity and can be
/// animated.
struct LumenGlow: ViewModifier {
    var radius: CGFloat
    var intensity: Double
    func body(content: Content) -> some View {
        let i = min(max(intensity, 0), 1)
        // The colored light is the spectrum masked by the blurred shape, in the caret's two widths; it sits behind the
        // content so the shape itself stays white.
        content
            .shadow(color: .white.opacity(0.5 * i), radius: radius * 0.25)
            .background {
                GeometryReader { g in
                    let pad = radius * 3
                    Lumen.gradient(height: g.size.height, pad: pad)
                        .frame(width: g.size.width + 2 * pad, height: g.size.height + 2 * pad)
                        .position(x: g.size.width / 2, y: g.size.height / 2)
                }
                .mask {
                    ZStack {
                        content.blur(radius: radius * 0.45).opacity(0.9 * i)
                        content.blur(radius: radius * 1.1).opacity(0.75 * i)
                    }
                }
            }
    }
}

public extension View {
    /// Applies the `Lumen` glow. Reserve it for elements that mean the assistant is working.
    func lumenGlow(radius: CGFloat = 6, intensity: Double = 1) -> some View {
        modifier(LumenGlow(radius: radius, intensity: intensity))
    }
}
