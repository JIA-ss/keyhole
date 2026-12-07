import Foundation
import CoreGraphics

/// Class rules that need only CoreGraphics window-list facts: no Accessibility (design 6.6, 9.3).
public enum WindowRules {
    /// `kCGPopUpMenuWindowLevel`: pop-up menus.
    public static let popupLayer = 101
    /// A target window on a non-zero layer covering at least this share of the display is an overlay.
    public static let overlayCoverage = 0.60
    /// Windows smaller than this in either dimension are ignored (points).
    public static let minimumSize: CGFloat = 2
    /// When the mask covers at least this share of the stage, a cached all-black frame is used.
    public static let fullMaskCoverage = 0.95
    /// An unclassified window up to this size is left unmasked: it is the size of a menu, tooltip or
    /// small popover, and it receives no input while unknown anyway. The numbers are an implementation
    /// choice; the design only says "larger than the popup rule allows". See docs/deviations.md.
    public static let unknownUnmaskedMaxSize = CGSize(width: 480, height: 640)

    /// Area of a rectangle, zero for null or empty ones.
    public static func area(_ r: CGRect) -> Double {
        r.isNull || r.isEmpty ? 0 : Double(r.width) * Double(r.height)
    }

    /// Share of `display` covered by `rect`, 0...1.
    public static func coverage(of rect: CGRect, in display: CGRect) -> Double {
        let total = area(display)
        guard total > 0 else { return 0 }
        return area(rect.intersection(display)) / total
    }

    /// Share of `container` covered by the union of `rects`, 0...1. Exact (coordinate compression),
    /// so overlapping rectangles are not counted twice.
    public static func unionCoverage(of rects: [CGRect], in container: CGRect) -> Double {
        let total = area(container)
        guard total > 0 else { return 0 }
        let clipped = rects.map { $0.intersection(container) }.filter { !$0.isNull && !$0.isEmpty }
        guard !clipped.isEmpty else { return 0 }
        let xs = Array(Set(clipped.flatMap { [$0.minX, $0.maxX] })).sorted()
        let ys = Array(Set(clipped.flatMap { [$0.minY, $0.maxY] })).sorted()
        guard xs.count >= 2, ys.count >= 2 else { return 0 }
        var covered = 0.0
        for xi in 0..<(xs.count - 1) {
            for yi in 0..<(ys.count - 1) {
                let cx = (xs[xi] + xs[xi + 1]) / 2, cy = (ys[yi] + ys[yi + 1]) / 2
                if clipped.contains(where: { cx > $0.minX && cx < $0.maxX && cy > $0.minY && cy < $0.maxY }) {
                    covered += Double(xs[xi + 1] - xs[xi]) * Double(ys[yi + 1] - ys[yi])
                }
            }
        }
        return min(1, covered / total)
    }

    /// `true` for windows that take part in the stage and in hit-testing: at least 2 pt in both
    /// dimensions and not fully transparent.
    public static func isEligible(rect: CGRect, alpha: Double) -> Bool {
        rect.width >= minimumSize && rect.height >= minimumSize && alpha > 0
    }

    /// The overlay rule: a target-owned window on a non-zero layer covering 60% or more of the
    /// display frame. Aimed at in-app screenshot tools that put a frozen picture of the whole desktop
    /// into the app's own windows.
    public static func isOverlay(layer: Int, rect: CGRect, display: CGRect) -> Bool {
        layer != 0 && coverage(of: rect, in: display) >= overlayCoverage
    }

    /// The class of a **target** window from CG facts alone: `overlay`, `popup` (layer 101), or
    /// `unknown`, meaning Accessibility has to decide.
    public static func cgClass(layer: Int, rect: CGRect, display: CGRect) -> WindowClass {
        if isOverlay(layer: layer, rect: rect, display: display) { return .overlay }
        if layer == popupLayer { return .popup }
        return .unknown
    }

    /// Combines the CG rules with an Accessibility verdict. CG `overlay` always wins; a layer-101
    /// window is a popup unless AX found a file panel; otherwise the AX verdict, or `unknown`
    /// without one.
    public static func combinedClass(layer: Int, rect: CGRect, display: CGRect, ax: WindowClass?) -> WindowClass {
        let cg = cgClass(layer: layer, rect: rect, display: display)
        if cg == .overlay { return .overlay }
        if let ax, ax == .filePanel || ax == .overlay || ax == .foreign { return ax }
        if cg == .popup { return .popup }
        return ax ?? .unknown
    }

    /// Whether a window of class `cls` has to be blacked out in the stream.
    /// - Parameter maskFilePanels: the owner's option to hide file panels.
    public static func needsMask(cls: WindowClass, rect: CGRect, maskFilePanels: Bool) -> Bool {
        switch cls {
        case .overlay: return true
        case .filePanel: return maskFilePanels
        case .unknown:
            return rect.width > unknownUnmaskedMaxSize.width || rect.height > unknownUnmaskedMaxSize.height
        case .standard, .popup, .foreign: return false
        }
    }
}
