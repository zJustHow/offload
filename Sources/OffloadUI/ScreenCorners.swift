import AppKit
import SwiftUI

/// The corners of a display's visible area, so light drawn along its edge can follow them. A MacBook with a notch has
/// rounded top corners and square bottom ones; an external display is square all round.
public enum ScreenCorners {
    /// Returns the radii that make `UnevenRoundedRectangle(cornerRadii:style: .continuous)` follow `screen`'s corners.
    ///
    /// Reads them off the display's outline, which AppKit keeps as the undocumented `NSScreen.bezelPath` (the notch
    /// included). Without it, assumes rounded top corners on a screen with a notch and square corners elsewhere.
    @MainActor public static func radii(of screen: NSScreen) -> RectangleCornerRadii {
        let selector = NSSelectorFromString("bezelPath")
        if screen.responds(to: selector), let outline = screen.perform(selector)?.takeUnretainedValue() as? NSBezierPath {
            let path = outline.cgPath, bounds = path.boundingBoxOfPath
            // The outline is in the screen's own coordinates; a box of another size is a shape this code doesn't know.
            if abs(bounds.width - screen.frame.width) < 1, abs(bounds.height - screen.frame.height) < 1 {
                return radii(of: path, in: bounds)
            }
        }
        guard screen.auxiliaryTopLeftArea != nil else { return RectangleCornerRadii() }
        return RectangleCornerRadii(topLeading: notchedTopRadius, topTrailing: notchedTopRadius)
    }

    /// The fallback radius of a notched screen's top corners: a 14-inch MacBook Pro's at its default scaling, read off
    /// its outline.
    static let notchedTopRadius: CGFloat = 19.5

    /// Returns the radii matching each corner of `outline`, a closed path in AppKit's coordinates (y up) whose bounding
    /// box is `bounds`. Each corner is measured on its diagonal, where a rounded corner leaves the widest gap, and
    /// converted to the continuous-curve radius that leaves the same gap; a gap under half a point counts as square.
    /// The rest of the outline (a notch, say) is ignored.
    static func radii(of outline: CGPath, in bounds: CGRect) -> RectangleCornerRadii {
        let limit = min(bounds.width, bounds.height) / 4
        func radius(_ corner: CGPoint, _ dx: CGFloat, _ dy: CGFloat) -> CGFloat {
            let gap = diagonalGap(outline, from: corner, dx: dx, dy: dy, limit: limit)
            return gap < 0.5 ? 0 : gap / continuousGapPerPoint
        }
        return RectangleCornerRadii(
            topLeading: radius(CGPoint(x: bounds.minX, y: bounds.maxY), 1, -1),
            bottomLeading: radius(CGPoint(x: bounds.minX, y: bounds.minY), 1, 1),
            bottomTrailing: radius(CGPoint(x: bounds.maxX, y: bounds.minY), -1, 1),
            topTrailing: radius(CGPoint(x: bounds.maxX, y: bounds.maxY), -1, -1))
    }

    /// The diagonal gap of SwiftUI's continuous corner per point of radius (about 0.29), measured off its own path so
    /// the conversion matches the shape the glow draws.
    static let continuousGapPerPoint: CGFloat = {
        let r: CGFloat = 100
        let path = UnevenRoundedRectangle(cornerRadii: RectangleCornerRadii(topLeading: r), style: .continuous)
            .path(in: CGRect(x: 0, y: 0, width: 10 * r, height: 10 * r)).cgPath
        return diagonalGap(path, from: .zero, dx: 1, dy: 1, limit: r) / r
    }()

    /// Returns how far `path` starts from `corner` along the diagonal heading (`dx`, `dy`), as the offset on each
    /// axis, found by bisection up to `limit`; 0 if the path isn't there at `limit` either.
    private static func diagonalGap(_ path: CGPath, from corner: CGPoint, dx: CGFloat, dy: CGFloat, limit: CGFloat) -> CGFloat {
        func inside(_ t: CGFloat) -> Bool { path.contains(CGPoint(x: corner.x + dx * t, y: corner.y + dy * t)) }
        guard inside(limit) else { return 0 }
        var outside: CGFloat = 0, within = limit
        for _ in 0..<32 {
            let mid = (outside + within) / 2
            if inside(mid) { within = mid } else { outside = mid }
        }
        return within
    }
}
