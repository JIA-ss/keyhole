import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
import VideoToolbox
import KeyholeCore

/// Full-frame JPEG (design 7.2): `VTCreateCGImageFromCVPixelBuffer` on the captured buffer, which
/// honours its matrix attachment, then ImageIO with a quality and an optional longest-edge cap.
/// Stateless; callable from any queue.
public enum JPEGEncoder {
    public struct Picture: Sendable {
        public var data: Data
        public var width: Int
        public var height: Int
    }

    /// The size a picture of `width` x `height` has after the longest-edge cap.
    public static func cappedSize(width: Int, height: Int, maxEdge: Int?) -> (width: Int, height: Int) {
        guard let maxEdge, maxEdge > 0, max(width, height) > maxEdge else { return (width, height) }
        let scale = Double(maxEdge) / Double(max(width, height))
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    /// The RGB picture of a pixel buffer, or `nil` when the format cannot be converted.
    public static func image(from buffer: CVPixelBuffer) -> CGImage? {
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr else { return nil }
        return image
    }

    /// Encodes `image`. With `maxEdge` smaller than the picture's longest edge, the picture is scaled
    /// down to it first.
    public static func encode(_ image: CGImage, quality: Double, maxEdge: Int? = nil) -> Picture? {
        var source = image
        let target = cappedSize(width: image.width, height: image.height, maxEdge: maxEdge)
        if target.width != image.width || target.height != image.height {
            guard let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: target.width, height: target.height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return nil }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
            guard let scaled = context.makeImage() else { return nil }
            source = scaled
        }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        let clamped = min(1, max(0.05, quality))
        CGImageDestinationAddImage(destination, source, [kCGImageDestinationLossyCompressionQuality: clamped] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return Picture(data: out as Data, width: source.width, height: source.height)
    }

    public static func encode(_ buffer: CVPixelBuffer, quality: Double, maxEdge: Int? = nil) -> Picture? {
        guard let image = image(from: buffer) else { return nil }
        return encode(image, quality: quality, maxEdge: maxEdge)
    }
}
