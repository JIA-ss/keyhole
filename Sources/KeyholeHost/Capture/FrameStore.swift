import Foundation
import CoreVideo
import KeyholeCore

/// One frame that passed the frame gate (design 6.4, step 7).
public struct CapturedFrame {
    public var pixelBuffer: CVPixelBuffer
    /// Capture time of the content, server monotonic milliseconds.
    public var contentTsMs: Double
    public var geometry: StageGeometry
    /// Rectangles to black out, output pixels. Empty when nothing is masked.
    public var maskRects: [CGRect]
    /// The stream generation this frame came from; frames of an older generation are discarded.
    public var generation: Int

    public init(pixelBuffer: CVPixelBuffer, contentTsMs: Double, geometry: StageGeometry, maskRects: [CGRect] = [],
                generation: Int = 0) {
        self.pixelBuffer = pixelBuffer
        self.contentTsMs = contentTsMs
        self.geometry = geometry
        self.maskRects = maskRects
        self.generation = generation
    }

    public var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
    public var height: Int { CVPixelBufferGetHeight(pixelBuffer) }
}

/// The latest-wins slot between the capture queue and the pipeline: a new frame replaces one that is
/// still waiting.
public final class FrameSlot {
    private let lock = NSLock()
    private var frame: CapturedFrame?
    private var replacedCount = 0

    public init() {}

    /// Returns `true` when a waiting frame was replaced.
    @discardableResult
    public func put(_ new: CapturedFrame) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let replaced = frame != nil
        if replaced { replacedCount += 1 }
        frame = new
        return replaced
    }

    public func take() -> CapturedFrame? {
        lock.lock()
        defer { lock.unlock() }
        let out = frame
        frame = nil
        return out
    }

    public var isOccupied: Bool {
        lock.lock()
        defer { lock.unlock() }
        return frame != nil
    }

    public func clear() {
        lock.lock()
        frame = nil
        lock.unlock()
    }

    /// Frames that were overwritten before the pipeline took them.
    public var replaced: Int {
        lock.lock()
        defer { lock.unlock() }
        return replacedCount
    }
}

/// The last complete frame, kept for refreshes, joins and the stall probe (design 6.4). Owned by the
/// `pipeline` queue; the retained-surface counter may be read from anywhere.
public final class FrameStore {
    public struct Stored {
        /// The picture as it was (or will be) encoded: already masked when `masked` is set.
        public var pixelBuffer: CVPixelBuffer
        public var contentTsMs: Double
        public var geometry: FrameGeometry
        public var masked: Bool
    }

    /// At most one frame in the slot, one being processed and `last` (design 6.4).
    public static let maxRetainedSurfaces = 3

    public private(set) var last: Stored?
    private let counter = Locked(0)

    public init() {}

    public func store(_ frame: Stored) {
        last = frame
    }

    /// Releases the stored frame (before a stream restart, or when capture stops).
    public func clear() {
        last = nil
    }

    /// Number of capture surfaces the pipeline holds right now: the slot, the frame in work and
    /// `last`. Maintained by the pipeline.
    public var retainedSurfaces: Int { counter.value }

    func setRetained(_ count: Int) {
        counter.set(count)
        assert(count <= FrameStore.maxRetainedSurfaces, "more capture surfaces retained than the stream's queue allows")
    }

    /// A 32x32 grid of luma samples; two pictures with the same hash look the same at that scale.
    /// Works on bi-planar 4:2:0 and on BGRA buffers.
    public static func lumaHash(_ buffer: CVPixelBuffer, grid: Int = 32) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        var out = [UInt8](repeating: 0, count: grid * grid)
        guard width > 0, height > 0 else { return out }
        let planar = CVPixelBufferIsPlanar(buffer)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer) else { return out }
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for gy in 0..<grid {
            let y = min(height - 1, (gy * height + height / 2) / grid)
            for gx in 0..<grid {
                let x = min(width - 1, (gx * width + width / 2) / grid)
                if planar {
                    out[gy * grid + gx] = bytes[y * stride + x]
                } else {
                    // BGRA: integer Rec. 709 luma.
                    let p = bytes + y * stride + x * 4
                    out[gy * grid + gx] = UInt8((Int(p[2]) * 54 + Int(p[1]) * 183 + Int(p[0]) * 19) >> 8)
                }
            }
        }
        return out
    }

    /// `true` when two hashes differ by more than `tolerance` in more than `allowed` samples.
    public static func hashesDiffer(_ a: [UInt8], _ b: [UInt8], tolerance: Int = 12, allowed: Int = 8) -> Bool {
        guard a.count == b.count else { return true }
        var different = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > tolerance {
            different += 1
            if different > allowed { return true }
        }
        return false
    }
}

/// Exact comparison of two captured pictures.
///
/// ScreenCaptureKit reports a dirty rectangle whenever anything on the display changed there, also
/// when the change belongs to a window the filter excludes (a video playing behind the target's
/// window). Such frames show exactly what the previous one showed; comparing the bytes tells them
/// apart from a real change, which dirty rectangles cannot.
public enum FrameCompare {
    /// `true` when both buffers have the same format and size and every visible sample is equal.
    /// Row padding is not compared.
    public static func identical(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        if a === b { return true }
        guard CVPixelBufferGetPixelFormatType(a) == CVPixelBufferGetPixelFormatType(b),
              CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b),
              CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b),
              CVPixelBufferGetPlaneCount(a) == CVPixelBufferGetPlaneCount(b) else { return false }
        guard CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }

        func rowsEqual(_ pa: UnsafeMutableRawPointer?, _ pb: UnsafeMutableRawPointer?, strideA: Int, strideB: Int,
                       rowBytes: Int, rows: Int) -> Bool {
            guard let pa, let pb, rowBytes <= strideA, rowBytes <= strideB else { return false }
            if strideA == strideB, strideA == rowBytes {
                return memcmp(pa, pb, rowBytes * rows) == 0
            }
            for row in 0..<rows where memcmp(pa + row * strideA, pb + row * strideB, rowBytes) != 0 {
                return false
            }
            return true
        }

        let planes = CVPixelBufferGetPlaneCount(a)
        if planes == 0 {
            // Packed formats (BGRA): four bytes per pixel.
            let width = CVPixelBufferGetWidth(a), height = CVPixelBufferGetHeight(a)
            let bytesPerPixel = CVPixelBufferGetPixelFormatType(a) == kCVPixelFormatType_32BGRA ? 4 : 0
            guard bytesPerPixel > 0 else { return false }
            return rowsEqual(CVPixelBufferGetBaseAddress(a), CVPixelBufferGetBaseAddress(b),
                             strideA: CVPixelBufferGetBytesPerRow(a), strideB: CVPixelBufferGetBytesPerRow(b),
                             rowBytes: width * bytesPerPixel, rows: height)
        }
        // Bi-planar 4:2:0: one byte per luma sample, two per chroma pair.
        let format = CVPixelBufferGetPixelFormatType(a)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, planes == 2 else { return false }
        for plane in 0..<planes {
            let width = CVPixelBufferGetWidthOfPlane(a, plane), height = CVPixelBufferGetHeightOfPlane(a, plane)
            guard width == CVPixelBufferGetWidthOfPlane(b, plane), height == CVPixelBufferGetHeightOfPlane(b, plane) else { return false }
            let rowBytes = plane == 0 ? width : width * 2
            guard rowsEqual(CVPixelBufferGetBaseAddressOfPlane(a, plane), CVPixelBufferGetBaseAddressOfPlane(b, plane),
                            strideA: CVPixelBufferGetBytesPerRowOfPlane(a, plane), strideB: CVPixelBufferGetBytesPerRowOfPlane(b, plane),
                            rowBytes: rowBytes, rows: height) else { return false }
        }
        return true
    }
}
