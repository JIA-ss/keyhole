import Foundation
import CoreVideo
import CoreGraphics
import KeyholeCore

/// Blacks out rectangles of a captured frame (design 6.4, step 4): the picture is copied into a
/// pooled buffer and the rectangles are filled there, so the capture surface itself is never
/// modified. When the mask covers 95% or more of the picture a cached all-black buffer is returned
/// instead of a copy.
///
/// Supports bi-planar 4:2:0 (`420f`, `420v`) and BGRA. Owned by the `pipeline` queue.
public final class MaskPainter {
    private var pool: CVPixelBufferPool?
    private var poolKey: (width: Int, height: Int, format: OSType)?
    private var black: CVPixelBuffer?

    public init() {}

    /// Drops the pool and the cached buffer (size change, capture stopped).
    public func reset() {
        pool = nil
        poolKey = nil
        black = nil
    }

    private func ensurePool(width: Int, height: Int, format: OSType) -> CVPixelBufferPool? {
        if let key = poolKey, key.width == width, key.height == height, key.format == format, let pool { return pool }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary, attributes as CFDictionary, &created)
        pool = created
        poolKey = (width, height, format)
        black = nil
        return created
    }

    private func newBuffer(like source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        guard let pool = ensurePool(width: width, height: height, format: CVPixelBufferGetPixelFormatType(source)) else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return nil }
        // Colour attachments (matrix, primaries, transfer) travel with the copy, so both encoders
        // read the same colours from it as from the capture surface.
        if let attachments = CVBufferCopyAttachments(source, .shouldPropagate) {
            CVBufferSetAttachments(out, attachments, .shouldPropagate)
        }
        return out
    }

    private static func isBiPlanar(_ format: OSType) -> Bool {
        format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    /// Luma value of black for the format: 0 for full range, 16 for video range.
    private static func blackLuma(_ format: OSType) -> UInt8 {
        format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 16 : 0
    }

    private static func fill(_ buffer: CVPixelBuffer, rect: CGRect) {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        // Whole pixels, grown to even coordinates so luma and chroma cover the same area.
        var x0 = max(0, Int(rect.minX.rounded(.down))), y0 = max(0, Int(rect.minY.rounded(.down)))
        var x1 = min(width, Int(rect.maxX.rounded(.up))), y1 = min(height, Int(rect.maxY.rounded(.up)))
        x0 -= x0 % 2
        y0 -= y0 % 2
        x1 = min(width, x1 + x1 % 2)
        y1 = min(height, y1 + y1 % 2)
        guard x1 > x0, y1 > y0 else { return }
        if isBiPlanar(format) {
            guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return }
            let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let luma = blackLuma(format)
            for y in y0..<y1 {
                memset(lumaBase + y * lumaStride + x0, Int32(luma), x1 - x0)
            }
            let chromaHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
            for y in (y0 / 2)..<min(chromaHeight, (y1 + 1) / 2) {
                // Interleaved Cb, Cr at half resolution: 128 is "no colour".
                memset(chromaBase + y * chromaStride + (x0 / 2) * 2, 128, ((x1 + 1) / 2 - x0 / 2) * 2)
            }
        } else {
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in y0..<y1 {
                let row = (base + y * stride + x0 * 4).assumingMemoryBound(to: UInt32.self)
                // BGRA little endian: opaque black.
                for x in 0..<(x1 - x0) { row[x] = 0xFF00_0000 }
            }
        }
    }

    private static func copy(_ source: CVPixelBuffer, into destination: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(source, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        if CVPixelBufferIsPlanar(source) {
            for plane in 0..<CVPixelBufferGetPlaneCount(source) {
                guard let from = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                      let to = CVPixelBufferGetBaseAddressOfPlane(destination, plane) else { continue }
                let fromStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                let toStride = CVPixelBufferGetBytesPerRowOfPlane(destination, plane)
                let rows = min(CVPixelBufferGetHeightOfPlane(source, plane), CVPixelBufferGetHeightOfPlane(destination, plane))
                if fromStride == toStride {
                    memcpy(to, from, rows * fromStride)
                } else {
                    let count = min(fromStride, toStride)
                    for row in 0..<rows { memcpy(to + row * toStride, from + row * fromStride, count) }
                }
            }
        } else {
            guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(destination) else { return }
            let fromStride = CVPixelBufferGetBytesPerRow(source), toStride = CVPixelBufferGetBytesPerRow(destination)
            let rows = min(CVPixelBufferGetHeight(source), CVPixelBufferGetHeight(destination))
            let count = min(fromStride, toStride)
            for row in 0..<rows { memcpy(to + row * toStride, from + row * fromStride, count) }
        }
    }

    /// Returns a copy of `source` with `rects` (output pixels) black, or the cached all-black buffer
    /// when they cover at least 95% of the picture. `nil` when the format is not supported or no
    /// buffer could be made; the caller must then drop the frame, never send it unmasked.
    public func paint(_ source: CVPixelBuffer, rects: [CGRect]) -> CVPixelBuffer? {
        let format = CVPixelBufferGetPixelFormatType(source)
        guard MaskPainter.isBiPlanar(format) || format == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        let coverage = WindowRules.unionCoverage(of: rects, in: full)
        if coverage >= WindowRules.fullMaskCoverage {
            if let black, let key = poolKey, key.width == width, key.height == height, key.format == format { return black }
            guard let buffer = newBuffer(like: source) else { return nil }
            CVPixelBufferLockBaseAddress(buffer, [])
            MaskPainter.fill(buffer, rect: full)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            black = buffer
            return buffer
        }
        guard let buffer = newBuffer(like: source) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        MaskPainter.copy(source, into: buffer)
        for rect in rects { MaskPainter.fill(buffer, rect: rect) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }
}
