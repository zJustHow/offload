import SwiftUI

/// Gradient values for the open notch surface: solid black at the top, where it meets the hardware notch, fading
/// into glass along the bottom edge as Spotlight's field does, plus the fade-out mask for long answers.
///
/// The glass is Liquid Glass (`glassEffect`, as in Spotlight) under a black layer whose opacity eases down to
/// `floorOpacity`. `.ultraThinMaterial` is not used: in this borderless panel it blurs the desktop into flat, opaque
/// gray. Under Reduce Transparency the system makes the glass opaque.
///
/// Apple publishes no numbers for this effect; the values are read off Spotlight screenshots and are approximations.
enum GlassFade {
    /// Fraction of the surface height that stays solid black. Must cover the notch's depth in every open phase.
    static let solidUntil: CGFloat = 0.5
    /// Black opacity remaining over the glass at the bottom edge. Nonzero so the footer and last text line stay
    /// readable over a bright desktop.
    static let floorOpacity: Double = 0.22
    /// Fraction of the answer's scroll area above which the text is fully opaque.
    static let textSolidUntil: CGFloat = 0.82

    private static func smoothstep(_ t: Double) -> Double { t * t * (3 - 2 * t) }

    /// Returns the black layer's gradient stops, top to bottom. `fade` 0 is solid black, 1 the full fade (clamped).
    /// Stop locations do not depend on `fade`, so changes in `fade` interpolate cleanly.
    static func surfaceStops(fade: Double) -> [Gradient.Stop] {
        let f = min(max(fade, 0), 1)
        var stops: [Gradient.Stop] = [.init(color: .black, location: 0), .init(color: .black, location: solidUntil)]
        for i in 1...8 {
            let t = Double(i) / 8
            // Eased rather than linear: a linear ramp shows a visible edge where the fade starts.
            let opacity = 1 - f * (1 - floorOpacity) * smoothstep(t)
            stops.append(.init(color: .black.opacity(opacity), location: solidUntil + (1 - solidUntil) * CGFloat(t)))
        }
        return stops
    }

    /// Returns the answer text mask: opaque down to `textSolidUntil`, then fading to clear at the bottom.
    static func textStops() -> [Gradient.Stop] {
        [.init(color: .black, location: 0), .init(color: .black, location: textSolidUntil), .init(color: .clear, location: 1)]
    }
}

/// The black layer's mask. `Animatable` so the gradient is recomputed every frame; a plain gradient would jump
/// between states.
private struct FadeMask: View, Animatable {
    var fade: Double
    var animatableData: Double { get { fade } set { fade = newValue } }
    var body: some View { LinearGradient(stops: GlassFade.surfaceStops(fade: fade), startPoint: .top, endPoint: .bottom) }
}

/// The notch's background: black, optionally fading into glass at the bottom, with an outside-only drop shadow.
struct NotchSurface: View {
    var shape: NotchShape
    /// 0 is solid black; 1 fades fully into glass at the bottom.
    var fade: Double
    var shadowOpacity: Double = 0

    var body: some View {
        ZStack {
            // Drop shadow, masked to outside the shape: a shadow under the glass would show through it.
            shape.fill(Color.black)
                .shadow(color: .black.opacity(shadowOpacity), radius: 9, y: 3)
                .mask {
                    ZStack { Rectangle().padding(-40); shape.blendMode(.destinationOut) }.compositingGroup()
                }
            // Glass below the black layer, visible where the black thins. Forced dark so it does not turn pale over
            // a light desktop.
            Color.clear.glassEffect(.regular, in: shape).environment(\.colorScheme, .dark).opacity(fade)
            shape.fill(Color.black).mask(FadeMask(fade: fade))
        }
    }
}
