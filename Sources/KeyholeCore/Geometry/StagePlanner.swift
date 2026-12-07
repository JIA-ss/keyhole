import Foundation
import CoreGraphics

/// `--scale`
public enum ScaleMode: Sendable, Equatable {
    case auto
    case fixed(Int)

    /// From the wire value of `set.scale` (0 auto, 1, 2) or the config.
    public init?(wire: Int) {
        switch wire {
        case 0: self = .auto
        case 1, 2: self = .fixed(wire)
        default: return nil
        }
    }
}

/// The controller's viewport, from `hello`/`set`.
public struct Viewport: Sendable, Equatable {
    public var vw: Int
    public var vh: Int
    public var dpr: Double

    public init(vw: Int, vh: Int, dpr: Double) {
        self.vw = vw; self.vh = vh; self.dpr = dpr
    }

    /// Device pixels.
    public var pixelWidth: Double { Double(vw) * dpr }
    public var pixelHeight: Double { Double(vh) * dpr }
}

/// Hard and owner-set limits of the output picture.
public struct OutputCeilings: Sendable, Equatable {
    /// `--max-scale`, 1 or 2.
    public var maxScale = 2
    public var maxWidth = 3840
    public var maxHeight = 2160
    /// Auto never picks k = 2 above this many output pixels.
    public var autoMaxPixels = 5_000_000

    public init(maxScale: Int = 2) {
        self.maxScale = maxScale
    }
}

/// Size of the encoded picture.
public struct OutputSize: Sendable, Equatable {
    /// Even pixel dimensions.
    public var width: Int
    public var height: Int
    /// Pixels per point that was asked for. The realised ratio is `width / stage.width`.
    public var k: Double
}

/// Stage decisions (design 6.3).
///
/// Desired stage = union of the group's eligible, non-overlay windows intersected with the display,
/// origin floored to whole points and size ceiled to a multiple of 8 pt, minimum 64x64.
/// Rules: same size -> translate; not contained -> grow now; strictly inside -> shrink after 1.0 s of
/// stability; at most 4 size changes per second.
public struct StagePlanner: Sendable {
    public static let sizeQuantum: CGFloat = 8
    public static let minimumEdge: CGFloat = 64
    public static let shrinkDelay: TimeInterval = 1.0
    public static let maxSizeChangesPerSecond = 4

    public private(set) var stage: CGRect?
    private var shrinkCandidate: CGRect?
    private var shrinkCandidateSince: TimeInterval = 0
    private var sizeChanges = SlidingWindowRate(limit: StagePlanner.maxSizeChangesPerSecond)

    public init() {}

    /// The stage the windows ask for, or `nil` when no window qualifies.
    ///
    /// - Parameter windows: target-group windows. Overlay and foreign windows, windows under 2 pt and
    ///   fully transparent ones are skipped.
    public static func desiredStage(windows: [WindowRect], display: CGRect) -> CGRect? {
        var union = CGRect.null
        for w in windows where w.cls != .overlay && w.cls != .foreign && WindowRules.isEligible(rect: w.rect, alpha: w.alpha) {
            let visible = w.rect.intersection(display)
            if !visible.isNull, !visible.isEmpty { union = union.union(visible) }
        }
        guard !union.isNull, !union.isEmpty else { return nil }
        return quantize(union, display: display)
    }

    /// Floors the origin, ceils the size to 8 pt (minimum 64) and keeps the result on the display.
    public static func quantize(_ rect: CGRect, display: CGRect) -> CGRect {
        let q = sizeQuantum
        var x = rect.minX.rounded(.down), y = rect.minY.rounded(.down)
        var w = max(minimumEdge, ((rect.maxX - x) / q).rounded(.up) * q)
        var h = max(minimumEdge, ((rect.maxY - y) / q).rounded(.up) * q)
        // The rounding may push the stage past the display edge: move it back, then clip. The clipped
        // size is floored to the quantum so the output stays aligned.
        if w > display.width { w = max(q, (display.width / q).rounded(.down) * q) }
        if h > display.height { h = max(q, (display.height / q).rounded(.down) * q) }
        if x + w > display.maxX { x = display.maxX - w }
        if y + h > display.maxY { y = display.maxY - h }
        if x < display.minX { x = display.minX }
        if y < display.minY { y = display.minY }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Applies the rules to a new desired stage and returns the stage to capture.
    /// `desired == nil` (no window) keeps the current stage.
    public mutating func update(desired: CGRect?, now: TimeInterval) -> CGRect? {
        guard let desired else {
            shrinkCandidate = nil
            return stage
        }
        guard let current = stage else {
            stage = desired
            _ = sizeChanges.allow(now: now)
            return stage
        }
        if desired == current {
            shrinkCandidate = nil
            return current
        }
        // Same size: translate. Not a size change, no encoder restart.
        if desired.size == current.size {
            shrinkCandidate = nil
            stage = desired
            return stage
        }
        if !current.contains(desired) {
            // Not contained: grow now, when the change budget allows it.
            shrinkCandidate = nil
            if sizeChanges.allow(now: now) { stage = desired }
            return stage
        }
        // Strictly inside: shrink after the desired stage held still for 1.0 s.
        if shrinkCandidate != desired {
            shrinkCandidate = desired
            shrinkCandidateSince = now
            return current
        }
        if now - shrinkCandidateSince >= StagePlanner.shrinkDelay, sizeChanges.allow(now: now) {
            stage = desired
            shrinkCandidate = nil
        }
        return stage
    }

    /// Forgets the current stage (target quit, capture restart).
    public mutating func reset() {
        stage = nil
        shrinkCandidate = nil
    }

    /// The output size for a stage.
    ///
    /// Auto picks k = 2 only if `Sw*2 <= 3840`, `Sh*2 <= 2160`, `Sw*Sh*4 <= 5,000,000` **and** the
    /// controller's `vw*dpr` or `vh*dpr` exceeds the k = 1 output; otherwise k = 1, so a 1x display
    /// does not receive four times the pixels. A stage larger than 3840x2160 at k = 1 is scaled down
    /// by `min(3840/Sw, 2160/Sh)`. A fixed scale is capped by `maxScale` and by the same pixel limits.
    /// Output dimensions are even.
    public static func outputSize(stage: CGSize, scaleMode: ScaleMode, viewport: Viewport?,
                                  ceilings: OutputCeilings = OutputCeilings()) -> OutputSize {
        let sw = max(1, Double(stage.width)), sh = max(1, Double(stage.height))
        let maxW = Double(ceilings.maxWidth), maxH = Double(ceilings.maxHeight)
        let maxScale = Double(min(max(ceilings.maxScale, 1), 2))
        var k: Double
        switch scaleMode {
        case .fixed(let n):
            k = min(Double(max(1, n)), maxScale)
        case .auto:
            k = 1
            if maxScale >= 2, sw * 2 <= maxW, sh * 2 <= maxH, sw * sh * 4 <= Double(ceilings.autoMaxPixels),
               let viewport, viewport.pixelWidth > sw || viewport.pixelHeight > sh {
                k = 2
            }
        }
        if sw * k > maxW || sh * k > maxH {
            k = min(k, maxW / sw, maxH / sh)
        }
        func even(_ v: Double) -> Int {
            let i = Int(v.rounded(.down))
            return max(2, i - (i % 2))
        }
        return OutputSize(width: even((sw * k).rounded()), height: even((sh * k).rounded()), k: k)
    }
}
