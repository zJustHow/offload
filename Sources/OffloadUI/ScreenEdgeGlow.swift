import SwiftUI

/// The whole-display glow shown while the assistant operates the Mac, a safety signal of who controls the mouse. It
/// wears the caret's Spotlight light (sky blue through mint to amber), drifting around the screen's edge. `corners`
/// are the display's own (`ScreenCorners`), so the light runs into square corners and follows rounded ones.
///
/// This is a still frame at `phase`, drawn by SwiftUI for previews and pixel tests. On screen the glow is
/// `ScreenEdgeGlowLayerView`, which Core Animation runs from the same rings, stops, turn and corners. Never hit-tested.
public struct ScreenEdgeGlowView: View {
    var visible: Bool
    var phase: Double
    var corners: RectangleCornerRadii
    public init(visible: Bool, phase: Double, corners: RectangleCornerRadii = RectangleCornerRadii()) {
        self.visible = visible; self.phase = phase; self.corners = corners
    }

    public var body: some View {
        let shape = UnevenRoundedRectangle(cornerRadii: corners, style: .continuous)
        ZStack {
            IntelligenceGlow(shape: shape, phase: phase, intensity: visible ? 1 : 0, lineWidth: ScreenEdgeGlowLayerView.lineWidth)
        }
        // The corners are the hardware's: leading is the left even in a right-to-left language, where SwiftUI would
        // otherwise mirror them.
        .environment(\.layoutDirection, .leftToRight)
        .animation(IntelligenceStyle.entrance, value: visible)
        .allowsHitTesting(false)
    }
}
