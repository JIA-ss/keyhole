import AppKit
import KeyholeCore

/// NSCursor.currentSystem returns a fresh image and hotspot, not a cursor type or owner PID.
/// Compare known cursors locally. No bitmap, hotspot or pointer position leaves the Mac.
@MainActor
enum SystemCursorShape {
    private struct Signature: Equatable {
        let size: CGSize
        let hotspot: CGPoint
        let pixels: Data
    }

    private static func signature(_ cursor: NSCursor) -> Signature? {
        let size = cursor.image.size
        guard size.width > 0, size.width <= 128, size.height > 0, size.height <= 128 else { return nil }
        var rect = CGRect(origin: .zero, size: size)
        guard let image = cursor.image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        let side = 64
        var pixels = Data(count: side * side * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
            return true
        }
        return rendered ? Signature(size: size, hotspot: cursor.hotSpot, pixels: pixels) : nil
    }

    private static let standards: [(TargetCursor, Signature)] = {
        let known: [(TargetCursor, NSCursor)] = [
            (.text, .iBeam), (.pointer, .pointingHand), (.crosshair, .crosshair), (.grab, .openHand),
            (.grabbing, .closedHand), (.horizontalResize, .resizeLeftRight), (.verticalResize, .resizeUpDown),
            (.notAllowed, .operationNotAllowed),
        ]
        return known.compactMap { kind, cursor in signature(cursor).map { (kind, $0) } }
    }()

    static func recognized() -> TargetCursor? {
        guard let cursor = NSCursor.currentSystem, let actual = signature(cursor) else { return nil }
        return standards.first { $0.1 == actual }?.0
    }
}
