import SwiftUI

/// The light of Spotlight's caret, as a style: a white core that gives off warm gold light below and a
/// hint of cool blue-white above. The notch caret wears it (`GlowCaretView`), and so do the few things
/// that mean "the assistant is alive and working": the breathing dot, the light sweeping through
/// "Thinking…", and Offload's mark. Nothing else glows: on buttons, cards or body text it would stop
/// meaning anything. These are the only hues the interface carries, and they stay pale and faint.
public enum Lumen {
    public typealias RGB = (r: CGFloat, g: CGFloat, b: CGFloat)
    /// Cool blue-white, above the light.
    public static let coolRGB: RGB = (0.70, 0.86, 1.00)
    /// Warm white, hugging the core.
    public static let warmWhiteRGB: RGB = (1.00, 0.96, 0.84)
    /// Warm gold, below the light: the strong one.
    public static let goldRGB: RGB = (1.00, 0.80, 0.42)

    public static var cool: Color { color(coolRGB) }
    public static var warmWhite: Color { color(warmWhiteRGB) }
    public static var gold: Color { color(goldRGB) }
    private static func color(_ c: RGB) -> Color { Color(.sRGB, red: c.r, green: c.g, blue: c.b) }

    /// The hues (in degrees) the light spreads over: gold to warm white, and the cool blue. A pixel
    /// tinted any other way, or more strongly, is a stray color, which is what the pixel tests look for.
    static let hueRanges: [ClosedRange<Double>] = [20...70, 180...240]

    /// The hue of an sRGB color in degrees, or nil for black, white and grays.
    static func hue(r: CGFloat, g: CGFloat, b: CGFloat) -> Double? {
        let mx = max(r, g, b), mn = min(r, g, b), d = Double(mx - mn)
        guard d > 0.0001 else { return nil }
        var h: Double
        if mx == r { h = Double(g - b) / d } else if mx == g { h = 2 + Double(b - r) / d } else { h = 4 + Double(r - g) / d }
        h *= 60
        return h < 0 ? h + 360 : h
    }

    /// The most saturated the light gets ((max - min) / max): its colors are pale, gold the strongest at
    /// 0.58. Fading it over black keeps that ratio (give or take 8-bit rounding in its faintest pixels);
    /// over gray it only drops. A saturated accent (system blue is 0.79) is a stray color even when its
    /// hue is close.
    static let maxSaturation: Double = 0.70

    /// Where the gold and the blue overlap they mix toward gray, through faint yellow-greens: any hue
    /// on the arc between the two is the light's own, as long as it stays this close to gray.
    static let blendSaturation: Double = 0.12

    /// Whether a tinted pixel belongs to this light (true for any gray too).
    static func allows(r: CGFloat, g: CGFloat, b: CGFloat) -> Bool {
        guard let h = hue(r: r, g: g, b: b) else { return true }
        let mx = max(r, g, b), saturation = Double((mx - min(r, g, b)) / mx)
        if saturation <= blendSaturation, hueRanges[0].lowerBound...hueRanges[1].upperBound ~= h { return true }
        return saturation <= maxSaturation && hueRanges.contains { $0.contains(h) }
    }
}

/// The light around a view, from its own shape: cool above, gold below, warm white close in.
/// `radius` is how far it spreads; `intensity` 0...1 dims it (and can breathe with the view).
struct LumenGlow: ViewModifier {
    var radius: CGFloat
    var intensity: Double
    func body(content: Content) -> some View {
        let i = min(max(intensity, 0), 1)
        // Each `.shadow` also shadows the ones before it, so the order matters: the warm white goes on
        // first, tight around the shape, and the cool and gold after it, pushed apart (cool up, gold
        // down) so both read, as on the caret. Last-applied warm white would tint everything gold.
        content
            .shadow(color: Lumen.warmWhite.opacity(0.5 * i), radius: radius * 0.3)
            .shadow(color: Lumen.cool.opacity(0.85 * i), radius: radius * 0.75, y: -radius * 0.55)
            .shadow(color: Lumen.gold.opacity(0.85 * i), radius: radius * 0.8, y: radius * 0.55)
    }
}

public extension View {
    /// Gives the view the caret's light (see `Lumen`). Keep it for what means "alive".
    func lumenGlow(radius: CGFloat = 6, intensity: Double = 1) -> some View {
        modifier(LumenGlow(radius: radius, intensity: intensity))
    }
}
