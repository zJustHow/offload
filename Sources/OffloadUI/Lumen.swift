import SwiftUI

/// The caret light, modeled on Spotlight's: a white core with warm gold below and faint cool blue-white above. Used
/// by the text caret (`GlowCaretView`) and by elements that mean "the assistant is working": the breathing dot, the
/// shimmer's lit letters, and Offload's mark. These are the interface's only hues; keep them pale and off buttons,
/// cards and body text.
public enum Lumen {
    public typealias RGB = (r: CGFloat, g: CGFloat, b: CGFloat)
    /// Cool blue-white, above the core.
    public static let coolRGB: RGB = (0.70, 0.86, 1.00)
    /// Warm white, close around the core.
    public static let warmWhiteRGB: RGB = (1.00, 0.96, 0.84)
    /// Warm gold, below the core; the strongest.
    public static let goldRGB: RGB = (1.00, 0.80, 0.42)

    public static var cool: Color { color(coolRGB) }
    public static var warmWhite: Color { color(warmWhiteRGB) }
    public static var gold: Color { color(goldRGB) }
    private static func color(_ c: RGB) -> Color { Color(.sRGB, red: c.r, green: c.g, blue: c.b) }

    /// Allowed hue ranges in degrees: gold to warm white, and cool blue. Pixel tests flag any other tint as stray.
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

    /// Maximum allowed saturation, (max - min) / max. Gold, the strongest, is 0.58; fading over black keeps the ratio
    /// (up to 8-bit rounding in faint pixels) and over gray lowers it. Saturated accents (system blue: 0.79) fail even
    /// with a nearby hue.
    static let maxSaturation: Double = 0.70

    /// Where gold and blue overlap they mix toward gray through faint yellow-greens, so any hue between the two ranges
    /// is allowed up to this saturation.
    static let blendSaturation: Double = 0.12

    /// Returns whether a pixel's color is gray or within the light's hue and saturation limits.
    static func allows(r: CGFloat, g: CGFloat, b: CGFloat) -> Bool {
        guard let h = hue(r: r, g: g, b: b) else { return true }
        let mx = max(r, g, b), saturation = Double((mx - min(r, g, b)) / mx)
        if saturation <= blendSaturation, hueRanges[0].lowerBound...hueRanges[1].upperBound ~= h { return true }
        return saturation <= maxSaturation && hueRanges.contains { $0.contains(h) }
    }
}

/// A `Lumen` glow following the view's shape: cool above, gold below, warm white close in. `radius` sets the spread;
/// `intensity` (0...1) scales the opacity and can be animated.
struct LumenGlow: ViewModifier {
    var radius: CGFloat
    var intensity: Double
    func body(content: Content) -> some View {
        let i = min(max(intensity, 0), 1)
        // Each `.shadow` also shadows the earlier ones, so order matters: tight warm white first, then cool and gold
        // offset up and down so both read, as on the caret. Applied last, the warm white would tint everything.
        content
            .shadow(color: Lumen.warmWhite.opacity(0.5 * i), radius: radius * 0.3)
            .shadow(color: Lumen.cool.opacity(0.85 * i), radius: radius * 0.75, y: -radius * 0.55)
            .shadow(color: Lumen.gold.opacity(0.85 * i), radius: radius * 0.8, y: radius * 0.55)
    }
}

public extension View {
    /// Applies the `Lumen` glow. Reserve it for elements that mean the assistant is working.
    func lumenGlow(radius: CGFloat = 6, intensity: Double = 1) -> some View {
        modifier(LumenGlow(radius: radius, intensity: intensity))
    }
}
