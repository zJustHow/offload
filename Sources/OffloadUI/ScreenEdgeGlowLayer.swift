import Accelerate
import AppKit
import QuartzCore
import SwiftUI

/// The whole-display glow as it runs on screen: `IntelligenceGlow`'s rings, stops and turn, following the display's
/// corners, drawn by Core Animation. Each ring is a conic gradient seen through a soft band along the edge. The band is
/// rendered once (a nine-slice image), and the turn and the stops' drift are layer animations, so the render server
/// runs them and the app does no work per frame.
///
/// Drawn by SwiftUI instead (`ScreenEdgeGlowView` in a `TimelineView`), every frame re-rasterized four full-display
/// blurred gradients on the main thread: measured on a 14-inch MacBook Pro, the main thread stayed at 100% and the
/// notch's own animations fell to about 6 fps whenever the glow was up. Never hit-tested.
@MainActor
final class ScreenEdgeGlowLayerView: NSView {
    /// The stroke width `IntelligenceGlow` is given for the display glow, and the gap kept from the display's edge.
    nonisolated static let lineWidth: CGFloat = 3.2
    nonisolated static let inset: CGFloat = 1
    /// Keyframes per second for the stops' drift and the fan's swing; Core Animation interpolates between them.
    static let keyframeRate: Double = 8

    /// How far along each edge a continuous corner of radius 1 curves before the edge runs straight (about 1.53),
    /// read off SwiftUI's own path, so the nine-slice image's stretched middle lies on the straight edge.
    nonisolated static let continuousReach: CGFloat = {
        let r: CGFloat = 100
        let path = UnevenRoundedRectangle(cornerRadii: RectangleCornerRadii(topLeading: r), style: .continuous)
            .path(in: CGRect(x: 0, y: 0, width: 10 * r, height: 10 * r)).cgPath
        var start = r
        path.applyWithBlock { e in
            let count: Int
            switch e.pointee.type {
            case .moveToPoint, .addLineToPoint: count = 1
            case .addQuadCurveToPoint: count = 2
            case .addCurveToPoint: count = 3
            default: count = 0
            }
            guard count > 0 else { return }
            let p = e.pointee.points[count - 1]
            if abs(p.y) < 1e-6, p.x > 0, p.x < 5 * r { start = max(start, p.x) }   // where the top edge's straight run begins
        }
        return start / r
    }()

    let corners: RectangleCornerRadii
    /// A fixed phase draws a still frame; nil animates (or rests, under Reduce Motion).
    private let phase: Double?
    private let root = CALayer()
    private var built: (size: CGSize, scale: CGFloat)?

    init(corners: RectangleCornerRadii = RectangleCornerRadii(), phase: Double? = nil) {
        self.corners = corners
        self.phase = phase ?? (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? MotionClock<EmptyView>.restingPhase : nil)
        super.init(frame: .zero)
        root.allowsGroupOpacity = true
        root.opacity = 0
        layer = root; wantsLayer = true     // layer-hosting: this view owns the tree
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); needsLayout = true }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true }

    /// Whether the glow is fading in or shown.
    var isVisible: Bool { root.opacity > 0 }

    /// Fades the glow in or out with the entrance curve. Repeating the current state does nothing.
    func setVisible(_ visible: Bool, animated: Bool = true) {
        let target: Float = visible ? 1 : 0
        guard root.opacity != target else { return }
        let from = root.presentation()?.opacity ?? root.opacity
        root.opacity = target
        guard animated else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        let c = IntelligenceStyle.entranceCurve
        fade.fromValue = from; fade.toValue = target; fade.duration = IntelligenceStyle.entranceDuration
        fade.timingFunction = CAMediaTimingFunction(controlPoints: Float(c.0), Float(c.1), Float(c.2), Float(c.3))
        root.add(fade, forKey: "fade")
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2, size = bounds.size
        guard size.width > 0, size.height > 0, built?.size != size || built?.scale != scale else { return }
        built = (size, scale)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.sublayers = Self.rings(size: size, scale: scale, corners: corners, phase: phase)
        CATransaction.commit()
    }

    // MARK: Building

    /// Returns each ring's layers for a view of `size` at `scale`, animated from now unless `phase` fixes a frame.
    static func rings(size: CGSize, scale: CGFloat, corners: RectangleCornerRadii, phase: Double?) -> [CALayer] {
        let now = phase ?? Date().timeIntervalSinceReferenceDate
        let largest = max(corners.topLeading, corners.topTrailing, corners.bottomLeading, corners.bottomTrailing)
        let diagonal = ceil(hypot(size.width, size.height))
        var out: [CALayer] = []
        for (i, ring) in IntelligenceStyle.glowRings.enumerated() {
            let w = lineWidth * ring.width
            guard let band = mask(size: size, corners: corners, inset: inset, width: w, sigma: ring.blur, scale: scale) else { continue }
            let animations = phase == nil ? self.animations(layer: i, fan: ring.fan, at: now) : [:]
            // The light reaches this far in from the edge (a rounded corner's band bulges in by its diagonal gap, under
            // 0.3 of its radius). The ring is drawn as four strips this deep, so the offscreen pass each mask needs
            // covers the edge rather than the whole display.
            let bulge = ScreenCorners.continuousGapPerPoint * largest
            let depth = min(ceil(inset + bulge + w + 3 * ring.blur + 2), floor(min(size.width, size.height) / 2))
            let strips = [CGRect(x: 0, y: 0, width: size.width, height: depth), CGRect(x: 0, y: size.height - depth, width: size.width, height: depth),
                          CGRect(x: 0, y: depth, width: depth, height: size.height - 2 * depth),
                          CGRect(x: size.width - depth, y: depth, width: depth, height: size.height - 2 * depth)]
            for strip in strips where strip.width > 0 && strip.height > 0 {
                let container = CALayer()
                container.frame = strip
                container.masksToBounds = true
                container.opacity = Float(ring.opacity)
                // The band and the gradient keep the whole view's geometry, so the strips join up seamlessly.
                let cutout = CALayer()
                cutout.frame = CGRect(origin: CGPoint(x: -strip.minX, y: -strip.minY), size: size)
                cutout.contents = band.image; cutout.contentsCenter = band.center; cutout.contentsScale = scale
                container.mask = cutout
                // As wide as the display's diagonal and centred on it, so it covers the display at any angle.
                let g = conic(colors: (IntelligenceStyle.hexes + [IntelligenceStyle.hexes[0]]).map(cgColor),
                              locations: IntelligenceStyle.gradientStops(phase: now, layer: i).map { Double($0.location) },
                              angle: phase == nil ? 0 : IntelligenceStyle.turn(phase: now, fan: ring.fan), side: diagonal)
                g.position = CGPoint(x: size.width / 2 - strip.minX, y: size.height / 2 - strip.minY)
                for (key, a) in animations { g.add(a, forKey: key) }
                container.addSublayer(g)
                out.append(container)
            }
        }
        return out
    }

    /// The animations of ring `layer`, starting at phase `now`: `IntelligenceStyle.turn` as the shared rotation plus the
    /// fan's swing (two additive rotations, each looping on its own period), and the stops' drift.
    static func animations(layer: Int, fan: Double, at now: Double) -> [String: CAAnimation] {
        let spinPeriod = 360 / IntelligenceStyle.turnSpeed
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0; spin.toValue = -2 * Double.pi
        spin.duration = spinPeriod

        let swingPeriod = 2 * .pi / IntelligenceStyle.fanRate
        let swing = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        swing.values = keyframes(period: swingPeriod) { -Self.swing(at: $0, fan: fan) * .pi / 180 }
        swing.duration = swingPeriod

        let drift = CAKeyframeAnimation(keyPath: "locations")
        drift.values = keyframes(period: IntelligenceStyle.driftPeriod) { locations(phase: $0, layer: layer) }
        drift.duration = IntelligenceStyle.driftPeriod

        for a in [spin, swing] as [CAPropertyAnimation] { a.isAdditive = true }
        for a in [spin, swing, drift] as [CAPropertyAnimation] {
            a.repeatCount = .infinity
            a.timeOffset = now.truncatingRemainder(dividingBy: a.duration)
            (a as? CAKeyframeAnimation)?.calculationMode = .linear
        }
        return ["spin": spin, "swing": swing, "drift": drift]
    }

    /// The fan's swing in degrees at time `t`: `IntelligenceStyle.turn` less its shared rotation.
    static func swing(at t: Double, fan: Double) -> Double {
        fan * IntelligenceStyle.fanReach * sin(t * IntelligenceStyle.fanRate + IntelligenceStyle.fanOffset)
    }

    private static func keyframes(period: Double, _ value: (Double) -> Any) -> [Any] {
        let n = Int((period * keyframeRate).rounded(.up))
        return (0...n).map { value(Double($0) / Double(n) * period) }
    }

    /// Returns a square conic gradient `side` points wide that looks like SwiftUI's
    /// `AngularGradient(stops:center: .center, angle: .degrees(angle))` with these colors at these locations. A conic
    /// gradient runs counterclockwise from its end point where SwiftUI's runs clockwise from its angle, so the stops are
    /// mirrored and the colors reversed, and the angle is a rotation the other way. Additive rotations (`animations`)
    /// turn it further.
    static func conic(colors: [CGColor], locations: [Double], angle: Double, side: CGFloat) -> CAGradientLayer {
        let g = CAGradientLayer()
        g.type = .conic
        g.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1, y: 0.5)
        g.colors = colors.reversed()
        g.locations = mirrored(locations)
        g.transform = CATransform3DMakeRotation(-angle * .pi / 180, 0, 0, 1)
        return g
    }

    /// `IntelligenceStyle.gradientStops` in the order `conic` puts them.
    static func locations(phase: Double, layer: Int) -> [NSNumber] {
        mirrored(IntelligenceStyle.gradientStops(phase: phase, layer: layer).map { Double($0.location) })
    }

    static func mirrored(_ locations: [Double]) -> [NSNumber] { locations.reversed().map { NSNumber(value: 1 - $0) } }

    static func cgColor(_ hex: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// Returns the band `IntelligenceGlow` strokes for one ring, `width` points wide inside the rounded rectangle
    /// `inset` from the edges, blurred by `sigma` points (SwiftUI's blur radius is the Gaussian's standard deviation,
    /// measured), as white with that alpha at `scale`. When the view is large enough the image is nine-slice: the corners
    /// at full size with one point of edge between them, which `center` (unit coordinates) stretches.
    static func mask(size: CGSize, corners: RectangleCornerRadii, inset: CGFloat, width w: CGFloat, sigma: CGFloat, scale: CGFloat) -> (image: CGImage, center: CGRect)? {
        let largest = max(corners.topLeading, corners.topTrailing, corners.bottomLeading, corners.bottomTrailing)
        let m = ceil(inset + max(continuousReach * largest, w) + 3 * sigma + 1)
        let nine = 2 * m + 1 <= min(size.width, size.height)
        let box = nine ? CGSize(width: 2 * m + 1, height: 2 * m + 1) : size
        let pw = Int((box.width * scale).rounded()), ph = Int((box.height * scale).rounded())
        guard pw > 0, ph > 0 else { return nil }
        var alpha = [UInt8](repeating: 0, count: pw * ph)
        let drawn: Bool = alpha.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.scaleBy(x: CGFloat(pw) / box.width, y: CGFloat(ph) / box.height)
            ctx.translateBy(x: 0, y: box.height); ctx.scaleBy(x: 1, y: -1)   // SwiftUI's y-down, so the corners land where named
            let rect = CGRect(origin: .zero, size: box).insetBy(dx: inset, dy: inset)
            let band = UnevenRoundedRectangle(cornerRadii: corners, style: .continuous).inset(by: w / 2).path(in: rect)
                .strokedPath(StrokeStyle(lineWidth: w)).cgPath
            ctx.addPath(band); ctx.setFillColor(gray: 1, alpha: 1); ctx.fillPath()
            return true
        }
        guard drawn else { return nil }
        if sigma > 0 { blur(&alpha, width: pw, height: ph, sigma: Float(sigma * scale)) }
        // White at that alpha, premultiplied: a layer mask shows nothing through an alpha-only image (measured).
        var rgba = [UInt8](repeating: 0, count: pw * ph * 4)
        alpha.withUnsafeMutableBytes { a in
            rgba.withUnsafeMutableBytes { out in
                var plane = vImage_Buffer(data: a.baseAddress, height: vImagePixelCount(ph), width: vImagePixelCount(pw), rowBytes: pw)
                var dest = vImage_Buffer(data: out.baseAddress, height: vImagePixelCount(ph), width: vImagePixelCount(pw), rowBytes: pw * 4)
                _ = vImageConvert_Planar8toARGB8888(&plane, &plane, &plane, &plane, &dest, vImage_Flags(kvImageNoFlags))
            }
        }
        let made: CGImage? = rgba.withUnsafeMutableBytes { buf in
            CGContext(data: buf.baseAddress, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        guard let image = made else { return nil }
        let center = nine ? CGRect(x: m / box.width, y: m / box.height, width: 1 / box.width, height: 1 / box.height) : CGRect(x: 0, y: 0, width: 1, height: 1)
        return (image, center)
    }

    /// Gaussian-blurs an 8-bit plane in place, in floating point; outside it counts as transparent.
    static func blur(_ plane: inout [UInt8], width: Int, height: Int, sigma: Float) {
        let r = Int(ceil(3 * sigma))
        var k = (0...(2 * r)).map { exp(-pow(Float($0 - r), 2) / (2 * sigma * sigma)) }
        let sum = k.reduce(0, +); k = k.map { $0 / sum }
        var a = [Float](repeating: 0, count: plane.count), b = a
        let rowF = width * MemoryLayout<Float>.stride
        plane.withUnsafeMutableBytes { p in
            a.withUnsafeMutableBytes { pa in
                b.withUnsafeMutableBytes { pb in
                    var src8 = vImage_Buffer(data: p.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                    var fa = vImage_Buffer(data: pa.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowF)
                    var fb = vImage_Buffer(data: pb.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowF)
                    let fill = vImage_Flags(kvImageBackgroundColorFill)
                    vImageConvert_Planar8toPlanarF(&src8, &fa, 1, 0, vImage_Flags(kvImageNoFlags))
                    vImageConvolve_PlanarF(&fa, &fb, nil, 0, 0, k, 1, UInt32(k.count), 0, fill)   // across
                    vImageConvolve_PlanarF(&fb, &fa, nil, 0, 0, k, UInt32(k.count), 1, 0, fill)   // down
                    vImageConvert_PlanarFtoPlanar8(&fa, &src8, 1, 0, vImage_Flags(kvImageNoFlags))
                }
            }
        }
    }
}
