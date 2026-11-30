import SwiftUI

/// The whole-display glow shown while the assistant operates the Mac, a safety signal of who controls the mouse. It
/// wears the caret's Spotlight light (sky blue through mint to amber), drifting around the screen's edge. `corners`
/// are the display's own (`ScreenCorners`), so the light runs into square corners and follows rounded ones.
/// Never hit-tested; a non-nil `phase` renders a still frame.
public struct ScreenEdgeGlowView: View {
    var visible: Bool
    var phase: Double?
    var corners: RectangleCornerRadii
    public init(visible: Bool, phase: Double? = nil, corners: RectangleCornerRadii = RectangleCornerRadii()) {
        self.visible = visible; self.phase = phase; self.corners = corners
    }

    public var body: some View {
        let shape = UnevenRoundedRectangle(cornerRadii: corners, style: .continuous)
        ZStack {
            if let phase { IntelligenceGlow(shape: shape, phase: phase, intensity: visible ? 1 : 0, lineWidth: 3.2) }
            else { AnimatedGlow(shape: shape, intensity: visible ? 1 : 0, lineWidth: 3.2) }
        }
        // The corners are the hardware's: leading is the left even in a right-to-left language, where SwiftUI would
        // otherwise mirror them.
        .environment(\.layoutDirection, .leftToRight)
        .animation(IntelligenceStyle.entrance, value: visible)
        .allowsHitTesting(false)
    }
}
