import SwiftUI

/// Gradient values for the open notch surface: solid black at the top, where it meets the hardware notch, fading
/// into glass along the bottom edge as Spotlight's field does, plus the mask that fades long answers and questions
/// out where they are scrolled out of view (`ScrollFade`).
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
    /// How far a scrolling answer or question fades in from an edge: one line of the answer's type with the spacing
    /// after it (22 pt), as the request field fades by one of its lines (`NotchInputScrollView.fadeHeight`).
    static let textFadeReach = NotchLayout.questionLineHeight + NotchLayout.answerLineSpacing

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

    /// Returns the mask for scrolled text `height` tall, top to bottom, as the request field's: opaque, fading to
    /// clear at an edge with text scrolled out of view beyond it (`above`, `below`, in points). A fade reaches as far
    /// in as the text is scrolled past that edge, up to `reach`: the field scrolls by whole lines, so its fade is
    /// always a line deep, but this text scrolls smoothly, and a full fade switched on at the first point of a scroll
    /// would dim the line at the edge all at once. Each fade is at most half the height.
    static func scrollStops(height: CGFloat, above: CGFloat, below: CGFloat, reach: CGFloat = textFadeReach) -> [Gradient.Stop] {
        guard height > 0 else { return [.init(color: .black, location: 0), .init(color: .black, location: 1)] }
        // Under half a point is the text at rest, as in the field (`NotchInputScrollView.fadesTop`).
        func depth(_ beyond: CGFloat) -> CGFloat { beyond > 0.5 ? min(beyond, reach, height / 2) / height : 0 }
        let top = depth(above), bottom = depth(below)
        return [.init(color: top > 0 ? .clear : .black, location: 0), .init(color: .black, location: top),
                .init(color: .black, location: 1 - bottom), .init(color: bottom > 0 ? .clear : .black, location: 1)]
    }
}

/// Fades a scroll view's text out at an edge with more of it beyond, as the request field does
/// (`NotchInputScrollView`): at rest at the top only the bottom fades, scrolled to the end only the top, and in
/// between both, so a line half scrolled out of view is never cut off sharply. `GlassFade.scrollStops` has the values.
struct ScrollFade: ViewModifier {
    /// How far the text is scrolled past each edge, each capped at the fade's reach so that scrolling through the
    /// middle, where neither changes, does not redraw the mask.
    private struct Beyond: Equatable { var above: CGFloat = 0, below: CGFloat = 0 }
    @State private var beyond = Beyond()

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Beyond.self) { g in
                let reach = GlassFade.textFadeReach
                let above = g.contentOffset.y + g.contentInsets.top
                let below = g.contentSize.height + g.contentInsets.bottom - g.containerSize.height - g.contentOffset.y
                return Beyond(above: min(max(above, 0), reach), below: min(max(below, 0), reach))
            } action: { _, new in
                beyond = new
            }
            .mask {
                GeometryReader { g in
                    LinearGradient(stops: GlassFade.scrollStops(height: g.size.height, above: beyond.above, below: beyond.below),
                                   startPoint: .top, endPoint: .bottom)
                }
            }
    }
}

extension View {
    /// Fades this scroll view's text out where it is scrolled out of view (`ScrollFade`).
    func scrollFade() -> some View { modifier(ScrollFade()) }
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
