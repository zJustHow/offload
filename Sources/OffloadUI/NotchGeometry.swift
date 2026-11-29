import CoreGraphics
import Foundation

/// Where the notch is, in the coordinate space of the screen (origin bottom-left, as AppKit uses).
public struct NotchGeometry: Equatable, Sendable {
    public var screenFrame: CGRect
    /// The notch itself (or, on a Mac without one, a pill-sized stand-in under the menu bar).
    public var rect: CGRect
    public var hasHardwareNotch: Bool

    public var width: CGFloat { rect.width }
    public var height: CGFloat { rect.height }

    /// - Parameters mirror `NSScreen`: the safe-area inset at the top, and the menu-bar areas on
    ///   either side of the notch (`auxiliaryTopLeftArea` / `auxiliaryTopRightArea`).
    ///
    /// Notches differ between Macs, and in points they also change with the display's scaling, so
    /// nothing here is a model table: the width is the gap between the two menu-bar areas and the
    /// height the deepest of the safe-area inset and those areas.
    public static func compute(screenFrame: CGRect, safeAreaTop: CGFloat, topLeft: CGRect?, topRight: CGRect?) -> NotchGeometry {
        if safeAreaTop > 0, let left = topLeft, let right = topRight {
            let notchWidth = max(0, right.minX - left.maxX)
            let height = max(safeAreaTop, left.height, right.height)
            return NotchGeometry(
                screenFrame: screenFrame,
                rect: CGRect(x: left.maxX, y: screenFrame.maxY - height, width: notchWidth, height: height),
                hasHardwareNotch: notchWidth > 0)
        }
        // No notch: a compact pill centered at the very top, about the size of a notch.
        let w: CGFloat = 190, h: CGFloat = 30
        return NotchGeometry(
            screenFrame: screenFrame, rect: CGRect(x: screenFrame.midX - w / 2, y: screenFrame.maxY - h, width: w, height: h), hasHardwareNotch: false)
    }

    /// Whether a point (screen coordinates) falls in the notch, with a little forgiveness.
    public func contains(_ point: CGPoint, slop: CGFloat = 6) -> Bool { rect.insetBy(dx: -slop, dy: -slop).contains(point) }
}

/// How big the assistant's surface should be in each state. Pure so it can be tested; the view
/// animates between these sizes.
public enum NotchLayout {
    /// An answer longer than this (in characters) gets a scroll view.
    public static let longAnswer = 420

    /// Whether the surface dissolves from black into frosted glass along its bottom edge: whenever it is open.
    /// Not while hidden, when it must be solid black to merge into the hardware notch, nor as the
    /// menu-bar strip, which is only as tall as the notch and sits right beside it.
    public static func fadesToGlass(phase: NotchModel.Phase) -> Bool { phase != .hidden && phase != .compact }

    /// The widest an open surface gets, leaving room around it in the panel.
    public static let maxWidth: CGFloat = 600

    /// An open surface's width: at least `minimum` (what its content needs), and always `margin` wider
    /// than the notch, so its shoulders clear the cutout by the same amount on a wide notch as on a
    /// narrow one. The margins are what the minimums leave around a 185-pt notch (a 14-inch MacBook Pro
    /// at its default scaling), so that notch looks exactly as before.
    static func width(_ minimum: CGFloat, margin: CGFloat, notch: CGSize) -> CGFloat {
        min(max(minimum, notch.width + margin), maxWidth)
    }

    /// - `steps`: earlier steps drawn under the current one (the current step is the header, so 0 is just the header);
    /// - `checklist`: rows of the assistant's checklist being drawn; `planLines`: lines of a plan awaiting
    ///   approval (0 for an ordinary question); `options`: answer buttons under a question.
    ///
    /// Every size is measured from the real notch: hidden is the notch itself, the menu-bar strip is the
    /// notch plus a wing either side, and open surfaces start below the notch's own depth.
    public static func size(phase: NotchModel.Phase, notch: CGSize, steps: Int = 0, answerLength: Int = 0, checklist: Int = 0, planLines: Int = 0, options: Int = 0) -> CGSize {
        let top = notch.height
        switch phase {
        case .hidden: return CGSize(width: notch.width, height: notch.height)
        case .compact: return CGSize(width: notch.width + 2 * 104, height: notch.height)
        // Just the round field (8 pt under the notch, 46 tall, 14 of padding below) and a sliver of glass.
        case .input: return CGSize(width: width(500, margin: 315, notch: notch), height: top + 70)
        case .thinking: return CGSize(width: width(420, margin: 235, notch: notch), height: top + 52)
        case .working:
            let list = checklist > 0 ? 8 + 20 * CGFloat(min(checklist, NotchModel.maxChecklistRows)) : 0
            return CGSize(width: width(480, margin: 295, notch: notch), height: top + 50 + 20 * CGFloat(min(steps, NotchModel.maxTrailRows)) + list)
        case .confirm:
            return CGSize(width: width(480, margin: 295, notch: notch), height: planLines > 0 ? top + 124 + 22 * CGFloat(min(planLines, NotchModel.maxPlanLines)) : top + 168)
        case .question:
            return CGSize(width: width(480, margin: 295, notch: notch), height: top + 118 + 34 * CGFloat(min(options, NotchModel.maxOptions)))
        case .error: return CGSize(width: width(440, margin: 255, notch: notch), height: top + 84)
        case .prompt: return CGSize(width: width(480, margin: 295, notch: notch), height: top + 132)
        case .answer:
            let w = width(540, margin: 355, notch: notch)
            // About 56 characters fit on a line of the 540-pt card (22 pt of padding each side); a wider card fits more.
            let perLine = 56 * Double(w - 44) / Double(540 - 44)
            let lines = max(2, Int((Double(answerLength) / perLine).rounded(.up)))
            return CGSize(width: w, height: top + min(380, 72 + CGFloat(lines) * 21))
        }
    }

    /// Corner radii, all in proportion to the notch's depth, so a deeper notch gets rounder corners
    /// and the surface keeps the same shape on every Mac. Hidden and the menu-bar strip use the hardware
    /// notch's own corner (about a third of its height): the strip reads as the notch grown sideways,
    /// and the surface retracts into the real cutout and merges with it. Open surfaces are generous;
    /// at a 32-pt notch they are 10 and 28 (8 and 22 for the short ones).
    public static func radii(phase: NotchModel.Phase, notchHeight: CGFloat = 32) -> (top: CGFloat, bottom: CGFloat) {
        let h = notchHeight
        switch phase {
        case .hidden, .compact: let r = h / 3; return (max(r - 4, 0), r)
        case .thinking, .error: return (h * 0.25, h * 0.6875)
        default: return (h * 0.3125, h * 0.875)
        }
    }
}
