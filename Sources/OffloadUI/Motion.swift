import SwiftUI

private struct StillMotionKey: EnvironmentKey { static let defaultValue = false }

public extension EnvironmentValues {
    /// Forces still rendering for previews and tests: `MotionClock` rests (as under Reduce Motion) and
    /// `AdaptiveScroll` draws a static column.
    var stillMotion: Bool {
        get { self[StillMotionKey.self] }
        set { self[StillMotionKey.self] = newValue }
    }
}

/// The clock for continuous animations. Passes `fixedPhase` if set; under Reduce Motion or `stillMotion` it passes
/// `restingPhase`, a fixed pleasant frame; otherwise the current time in seconds.
struct MotionClock<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.stillMotion) private var still
    var minimumInterval: Double?
    var fixedPhase: Double?
    @ViewBuilder var content: (Double) -> Content

    static var restingPhase: Double { 2.6 }

    var body: some View {
        if let fixedPhase { content(fixedPhase) }
        else if reduceMotion || still { content(Self.restingPhase) }
        else if let minimumInterval { TimelineView(.animation(minimumInterval: minimumInterval)) { content($0.date.timeIntervalSinceReferenceDate) } }
        else { TimelineView(.animation) { content($0.date.timeIntervalSinceReferenceDate) } }
    }
}

/// Returns `animation`, or nil when `reduceMotion` is true.
public func intelligentAnimation(_ animation: Animation?, reduceMotion: Bool) -> Animation? { reduceMotion ? nil : animation }
