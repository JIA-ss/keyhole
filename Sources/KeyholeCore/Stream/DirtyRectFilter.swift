import Foundation
import CoreGraphics

/// The dirty gate (design 6.4, step 5): drop frames caused only by excluded apps redrawing under the
/// crop. `SCStreamFrameInfo.dirtyRects` are output-surface pixels relative to the stage.
public enum DirtyRectFilter {
    /// Pixels added on every side of a window rectangle.
    public static let outsetPx: CGFloat = 2
    /// Share of the output above which a frame counts as a large change.
    public static let largeDirtyShare = 0.5

    /// A window rectangle in output pixels: `(win.rect - stage.origin) * k`, outset 2 px.
    public static func windowRectPx(window: CGRect, stageOrigin: CGPoint, k: Double) -> CGRect {
        let kk = CGFloat(k)
        return CGRect(x: (window.minX - stageOrigin.x) * kk, y: (window.minY - stageOrigin.y) * kk,
                      width: window.width * kk, height: window.height * kk)
            .insetBy(dx: -outsetPx, dy: -outsetPx)
    }

    /// Whether to encode a frame.
    ///
    /// Encode when a refresh is forced, when `dirtyRects` is missing or empty (fail open), or when a
    /// dirty rectangle intersects a target window.
    ///
    /// - Parameters:
    ///   - dirtyRects: from the frame info, output pixels; `nil` when the attachment is absent.
    ///   - windowsPx: target windows from `windowRectPx`.
    public static func shouldEncode(dirtyRects: [CGRect]?, windowsPx: [CGRect], forced: Bool) -> Bool {
        if forced { return true }
        guard let dirtyRects, !dirtyRects.isEmpty else { return true }
        for d in dirtyRects where !d.isEmpty {
            for w in windowsPx where d.intersects(w) { return true }
        }
        return false
    }

    /// `true` when the dirty rectangles cover at least half of the output (a scroll, a window switch).
    /// A missing list counts as large.
    public static func isLargeDirty(dirtyRects: [CGRect]?, outputWidth: Int, outputHeight: Int,
                                    share: Double = largeDirtyShare) -> Bool {
        guard let dirtyRects, !dirtyRects.isEmpty else { return true }
        let output = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)
        return WindowRules.unionCoverage(of: dirtyRects, in: output) >= share
    }
}
