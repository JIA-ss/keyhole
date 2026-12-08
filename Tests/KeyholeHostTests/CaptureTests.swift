import XCTest
import CoreGraphics
import CoreVideo
import ImageIO
import KeyholeCore
@testable import KeyholeHost

/// Tier 1 for the capture and video stage: everything here runs on synthetic pixel buffers and
/// stated facts. No screen is captured, no window is opened and no permission is needed. The real
/// capture path is tier 2 (`scripts/test-capture.sh`).
enum Pixels {
    /// A bi-planar 4:2:0 full-range buffer (what ScreenCaptureKit delivers) filled by `luma`;
    /// chroma is neutral.
    static func nv12(width: Int, height: Int, luma: (Int, Int) -> UInt8 = { _, _ in 128 }) -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                         attributes as CFDictionary, &out)
        precondition(status == kCVReturnSuccess, "no pixel buffer")
        let buffer = out!
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<height {
            for column in 0..<width { y[row * yStride + column] = luma(column, row) }
        }
        let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for row in 0..<(height / 2) {
            for column in 0..<(width / 2 * 2) { c[row * cStride + column] = 128 }
        }
        return buffer
    }

    static func luma(_ buffer: CVPixelBuffer, _ x: Int, _ y: Int) -> UInt8 {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        return base[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x]
    }

    static func setLuma(_ buffer: CVPixelBuffer, _ x: Int, _ y: Int, _ value: UInt8) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        base[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x] = value
    }

    static func geometry(width: Int, height: Int, k: Double = 2, origin: CGPoint = CGPoint(x: 100, y: 50)) -> StageGeometry {
        let stage = CGRect(x: origin.x, y: origin.y, width: Double(width) / k, height: Double(height) / k)
        return StageGeometry(stage: stage, k: k, windows: [WindowRect(id: 1, pid: 10, layer: 0, rect: stage, cls: .standard)])
    }

    /// The NAL unit types of an AVCC access unit, or `nil` when the lengths do not add up.
    static func nalTypes(avcc: Data) -> [UInt8]? {
        var types: [UInt8] = []
        var offset = 0
        let bytes = [UInt8](avcc)
        while offset + 4 <= bytes.count {
            let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4
            guard length > 0, offset + length <= bytes.count else { return nil }
            types.append(bytes[offset] & 0x1f)
            offset += length
        }
        return offset == bytes.count ? types : nil
    }
}

extension XCTestCase {
    /// Polls `condition` until it holds.
    func waitUntil(_ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                   _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end {
                XCTFail("timed out waiting for \(what)", file: file, line: line)
                return
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
}

// MARK: - H.264

final class H264EncoderTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.encoder")

    private func makeEncoder(annexB: Bool = false, kbps: Int = 4000) throws -> (H264Encoder, Locked<[H264Encoder.Output]>) {
        try XCTSkipUnless(H264Encoder.probe().available, "no H.264 encoder on this machine")
        let encoder = H264Encoder(queue: queue, settings: .init(fps: 30, kbps: kbps, annexB: annexB))
        let outputs = Locked<[H264Encoder.Output]>([])
        encoder.onOutput = { output in outputs.withLock { $0.append(output) } }
        return (encoder, outputs)
    }

    private func tag(_ ts: Double, id: UInt32 = 1) -> H264Encoder.Tag {
        .init(captureTsMs: ts, geometry: FrameGeometry(id: id, stageOrigin: .zero, stageSize: CGSize(width: 160, height: 120), k: 2))
    }

    func testThePtsStepFollowsElapsedTimeWithinItsLimits() {
        XCTAssertEqual(H264Encoder.ptsStep(elapsed: nil, fps: 30), 3000, "one frame period when no time is known")
        XCTAssertEqual(H264Encoder.ptsStep(elapsed: nil, fps: 5), 18000)
        XCTAssertEqual(H264Encoder.ptsStep(elapsed: 0.05, fps: 30), 4500, "the time that passed")
        XCTAssertEqual(H264Encoder.ptsStep(elapsed: 0.0001, fps: 30), 750, "never less than 1/120 s")
        XCTAssertEqual(H264Encoder.ptsStep(elapsed: 0, fps: 30), 750)
        XCTAssertEqual(H264Encoder.ptsStep(elapsed: -1, fps: 30), 750, "a clock that went backwards still advances")
        XCTAssertEqual(H264Encoder.ptsStep(elapsed: 60, fps: 30), 18000, "never more than 0.2 s")
    }

    func testTheFirstFrameIsAKeyframeWithAnAvcCDescription() throws {
        let (encoder, outputs) = try makeEncoder()
        let buffer = Pixels.nv12(width: 320, height: 240) { x, y in UInt8((x + y) & 0xff) }
        queue.sync { XCTAssertTrue(encoder.encode(buffer, tag: tag(1))) }
        waitUntil("the first output") { outputs.value.count == 1 }
        let first = try XCTUnwrap(outputs.value.first)
        XCTAssertTrue(first.isKey)
        XCTAssertTrue(first.tag.flags.contains(.key))
        XCTAssertEqual(first.format.codec, .h264)
        XCTAssertEqual(first.format.width, 320)
        XCTAssertEqual(first.format.height, 240)
        XCTAssertTrue(first.format.codecString.hasPrefix("avc1.64"), "High profile: \(first.format.codecString)")
        let avcC = try XCTUnwrap(first.format.description)
        XCTAssertNoThrow(try AVC.parseAvcC(avcC))
        let types = try XCTUnwrap(Pixels.nalTypes(avcc: first.payload), "AVCC lengths add up")
        XCTAssertTrue(types.contains(5), "an IDR slice: \(types)")
        XCTAssertEqual(first.tag.captureTsMs, 1)
    }

    func testFollowingFramesAreNotKeyframesAndPtsAlwaysIncreasesAlsoForTheSameBuffer() throws {
        let (encoder, outputs) = try makeEncoder()
        let buffer = Pixels.nv12(width: 320, height: 240) { x, _ in UInt8(x & 0xff) }
        // The same buffer again and again, as a settle refresh does: the PTS must never repeat.
        for index in 0..<6 {
            queue.sync { _ = encoder.encode(buffer, at: 10 + Double(index) * 0.2, tag: tag(7)) }
        }
        waitUntil("six outputs") { outputs.value.count + queue.sync(execute: { encoder.framesDropped }) >= 6 }
        let all = outputs.value
        XCTAssertGreaterThanOrEqual(all.count, 2)
        XCTAssertTrue(all[0].isKey)
        XCTAssertTrue(all.dropFirst().allSatisfy { !$0.isKey }, "no keyframe without a request")
        for (a, b) in zip(all, all.dropFirst()) { XCTAssertGreaterThan(b.pts, a.pts) }
        XCTAssertTrue(all.allSatisfy { $0.tag.captureTsMs == 7 })
    }

    func testAKeyframeOnRequestAndWithForceKey() throws {
        let (encoder, outputs) = try makeEncoder()
        let buffer = Pixels.nv12(width: 320, height: 240)
        queue.sync { _ = encoder.encode(buffer, tag: tag(1)) }
        queue.sync { _ = encoder.encode(buffer, tag: tag(2)) }
        queue.sync {
            encoder.requestKeyframe()
            _ = encoder.encode(buffer, tag: tag(3))
        }
        queue.sync { _ = encoder.encode(buffer, tag: tag(4)) }
        queue.sync { _ = encoder.encode(buffer, forceKey: true, tag: tag(5)) }
        waitUntil("five outputs") { outputs.value.count + queue.sync(execute: { encoder.framesDropped }) >= 5 }
        let keys = Dictionary(uniqueKeysWithValues: outputs.value.map { ($0.tag.captureTsMs, $0.isKey) })
        XCTAssertEqual(keys[1], true)
        XCTAssertEqual(keys[3], true, "requested")
        XCTAssertEqual(keys[5], true, "forced")
        if let second = keys[2] { XCTAssertFalse(second) }
        if let fourth = keys[4] { XCTAssertFalse(fourth) }
    }

    func testAResolutionChangeStartsANewSessionWithAKeyframeOfTheNewSize() throws {
        let (encoder, outputs) = try makeEncoder()
        queue.sync { _ = encoder.encode(Pixels.nv12(width: 320, height: 240), tag: tag(1)) }
        waitUntil("the first size") { outputs.value.count == 1 }
        let generation = queue.sync { encoder.generation }
        queue.sync { _ = encoder.encode(Pixels.nv12(width: 480, height: 360), tag: tag(2, id: 2)) }
        waitUntil("the second size") { outputs.value.count == 2 }
        let second = outputs.value[1]
        XCTAssertTrue(second.isKey)
        XCTAssertEqual(second.format.width, 480)
        XCTAssertEqual(second.format.height, 360)
        XCTAssertNotEqual(second.format, outputs.value[0].format)
        XCTAssertGreaterThan(queue.sync { encoder.generation }, generation)
        XCTAssertEqual(queue.sync { encoder.currentSize?.width }, 480)
        // An odd size is what a window resize produces; the encoder must take it.
        queue.sync { _ = encoder.encode(Pixels.nv12(width: 322, height: 242), tag: tag(3, id: 3)) }
        waitUntil("the third size") { outputs.value.count == 3 }
        XCTAssertEqual(outputs.value[2].format.width, 322)
    }

    func testAnnexBOutputCarriesStartCodesAndParameterSetsOnKeyframes() throws {
        let (encoder, outputs) = try makeEncoder(annexB: true)
        let buffer = Pixels.nv12(width: 320, height: 240)
        queue.sync { _ = encoder.encode(buffer, tag: tag(1)) }
        waitUntil("an output") { outputs.value.count == 1 }
        let bytes = [UInt8](outputs.value[0].payload)
        XCTAssertEqual(Array(bytes.prefix(4)), [0, 0, 0, 1])
        XCTAssertEqual(bytes[4] & 0x1f, 7, "the keyframe starts with the SPS")
    }

    func testTeardownDiscardsOutputOfTheOldSession() throws {
        let (encoder, outputs) = try makeEncoder()
        let buffer = Pixels.nv12(width: 320, height: 240)
        queue.sync {
            _ = encoder.encode(buffer, tag: tag(1))
            encoder.teardown()
        }
        queue.sync { _ = encoder.encode(buffer, tag: tag(2)) }
        waitUntil("output of the new session") { outputs.value.contains { $0.tag.captureTsMs == 2 } }
        XCTAssertTrue(outputs.value.first { $0.tag.captureTsMs == 2 }?.isKey ?? false, "a new session starts with a keyframe")
        XCTAssertNil(queue.sync { () -> Int? in encoder.teardown(); return encoder.currentSize?.width })
    }
}

// MARK: - JPEG

final class JPEGEncoderTests: XCTestCase {
    func testTheLongestEdgeCap() {
        XCTAssertTrue(JPEGEncoder.cappedSize(width: 1280, height: 960, maxEdge: nil) == (1280, 960))
        XCTAssertTrue(JPEGEncoder.cappedSize(width: 1280, height: 960, maxEdge: 0) == (1280, 960))
        XCTAssertTrue(JPEGEncoder.cappedSize(width: 1280, height: 960, maxEdge: 2000) == (1280, 960), "never enlarged")
        XCTAssertTrue(JPEGEncoder.cappedSize(width: 1280, height: 960, maxEdge: 640) == (640, 480))
        let tall = JPEGEncoder.cappedSize(width: 300, height: 1200, maxEdge: 600)
        XCTAssertEqual(tall.height, 600)
        XCTAssertEqual(tall.width, 150)
    }

    private func decode(_ data: Data) throws -> (width: Int, height: Int, pixel: (Int, Int) -> [UInt8]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let copy = bytes
        return (width, height, { x, y in Array(copy[(y * width + x) * 4..<(y * width + x) * 4 + 3]) })
    }

    func testACompletePictureOfTheBufferWithItsLeftAndRightHalves() throws {
        let buffer = Pixels.nv12(width: 320, height: 240) { x, _ in x < 160 ? 40 : 220 }
        let picture = try XCTUnwrap(JPEGEncoder.encode(buffer, quality: 0.8))
        XCTAssertEqual(picture.width, 320)
        XCTAssertEqual(picture.height, 240)
        let bytes = [UInt8](picture.data)
        XCTAssertEqual(Array(bytes.prefix(2)), [0xff, 0xd8])
        XCTAssertEqual(Array(bytes.suffix(2)), [0xff, 0xd9])
        let decoded = try decode(picture.data)
        XCTAssertEqual(decoded.width, 320)
        let dark = decoded.pixel(60, 120), bright = decoded.pixel(260, 120)
        XCTAssertTrue(dark.allSatisfy { abs(Int($0) - 40) < 12 }, "\(dark)")
        XCTAssertTrue(bright.allSatisfy { abs(Int($0) - 220) < 12 }, "\(bright)")
    }

    func testTheCapShrinksThePictureAndKeepsItsContent() throws {
        let buffer = Pixels.nv12(width: 320, height: 240) { x, _ in x < 160 ? 40 : 220 }
        let picture = try XCTUnwrap(JPEGEncoder.encode(buffer, quality: 0.8, maxEdge: 160))
        XCTAssertEqual(picture.width, 160)
        XCTAssertEqual(picture.height, 120)
        let decoded = try decode(picture.data)
        XCTAssertEqual(decoded.width, 160)
        XCTAssertTrue(decoded.pixel(30, 60).allSatisfy { abs(Int($0) - 40) < 12 })
        XCTAssertTrue(decoded.pixel(130, 60).allSatisfy { abs(Int($0) - 220) < 12 })
    }
}

// MARK: - Masking, frame store

final class MaskPainterTests: XCTestCase {
    func testARectangleIsBlackInACopyAndTheSourceIsUntouched() throws {
        let source = Pixels.nv12(width: 200, height: 100) { _, _ in 200 }
        let painter = MaskPainter()
        let painted = try XCTUnwrap(painter.paint(source, rects: [CGRect(x: 20, y: 10, width: 60, height: 40)]))
        XCTAssertFalse(painted === source)
        XCTAssertEqual(Pixels.luma(painted, 50, 30), 0, "inside the rectangle")
        XCTAssertEqual(Pixels.luma(painted, 20, 10), 0)
        XCTAssertEqual(Pixels.luma(painted, 150, 30), 200, "outside")
        XCTAssertEqual(Pixels.luma(painted, 10, 5), 200)
        XCTAssertEqual(Pixels.luma(source, 50, 30), 200, "the captured surface is never modified")
    }

    func testAMaskOverNearlyEverythingGivesTheCachedBlackBuffer() throws {
        let source = Pixels.nv12(width: 200, height: 100) { _, _ in 200 }
        let painter = MaskPainter()
        let full = CGRect(x: 0, y: 0, width: 200, height: 96) // 96% of the picture
        let first = try XCTUnwrap(painter.paint(source, rects: [full]))
        let second = try XCTUnwrap(painter.paint(source, rects: [full]))
        XCTAssertTrue(first === second, "one all-black buffer is reused")
        XCTAssertEqual(Pixels.luma(first, 100, 99), 0, "the uncovered rest is black too")
        painter.reset()
        let third = try XCTUnwrap(painter.paint(Pixels.nv12(width: 100, height: 60), rects: [CGRect(x: 0, y: 0, width: 100, height: 60)]))
        XCTAssertEqual(CVPixelBufferGetWidth(third), 100)
    }

    func testAnUnsupportedPixelFormatIsRefused() {
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_24RGB, nil, &out)
        if let out {
            XCTAssertNil(MaskPainter().paint(out, rects: [CGRect(x: 0, y: 0, width: 8, height: 8)]),
                         "the caller drops the frame; it is never sent unmasked")
        }
    }
}

final class FrameStoreTests: XCTestCase {
    private func frame(_ ts: Double, generation: Int = 0) -> CapturedFrame {
        CapturedFrame(pixelBuffer: Pixels.nv12(width: 64, height: 64), contentTsMs: ts,
                      geometry: Pixels.geometry(width: 64, height: 64), generation: generation)
    }

    func testTheSlotKeepsOnlyTheNewestFrame() {
        let slot = FrameSlot()
        XCTAssertNil(slot.take())
        XCTAssertFalse(slot.put(frame(1)))
        XCTAssertTrue(slot.isOccupied)
        XCTAssertTrue(slot.put(frame(2)), "the waiting frame was replaced")
        XCTAssertEqual(slot.replaced, 1)
        XCTAssertEqual(slot.take()?.contentTsMs, 2)
        XCTAssertNil(slot.take())
        slot.put(frame(3))
        slot.clear()
        XCTAssertFalse(slot.isOccupied)
    }

    func testIdenticalComparesTheVisiblePixels() {
        let pattern: (Int, Int) -> UInt8 = { x, y in UInt8((x * 3 + y * 7) & 0xff) }
        let a = Pixels.nv12(width: 130, height: 70, luma: pattern)
        let b = Pixels.nv12(width: 130, height: 70, luma: pattern)
        XCTAssertTrue(FrameCompare.identical(a, a))
        XCTAssertTrue(FrameCompare.identical(a, b), "equal content in two buffers")
        Pixels.setLuma(b, 129, 69, pattern(129, 69) &+ 1)
        XCTAssertFalse(FrameCompare.identical(a, b), "one changed pixel in the last row")
        XCTAssertFalse(FrameCompare.identical(a, Pixels.nv12(width: 130, height: 72, luma: pattern)), "another size")
    }

    func testTheLumaHashSeesAChangedAreaAndIgnoresNoise() {
        let a = Pixels.nv12(width: 320, height: 320) { x, y in UInt8((x / 10 + y / 10) % 2 == 0 ? 60 : 180) }
        let same = Pixels.nv12(width: 320, height: 320) { x, y in UInt8(((x / 10 + y / 10) % 2 == 0 ? 60 : 180) + (x % 3)) }
        let changed = Pixels.nv12(width: 320, height: 320) { x, y in
            x < 160 && y < 160 ? 250 : UInt8((x / 10 + y / 10) % 2 == 0 ? 60 : 180)
        }
        let hash = FrameStore.lumaHash(a)
        XCTAssertEqual(hash.count, 32 * 32)
        XCTAssertFalse(FrameStore.hashesDiffer(hash, FrameStore.lumaHash(same)), "encoder-sized noise is not a change")
        XCTAssertTrue(FrameStore.hashesDiffer(hash, FrameStore.lumaHash(changed)), "a quarter of the picture changed")
        XCTAssertTrue(FrameStore.hashesDiffer(hash, []), "hashes of different sizes differ")
    }
}

// MARK: - Windows, stall policy, session state, target kind

final class WindowTrackerTests: XCTestCase {
    func testUnreadBadgeChangesAndUnavailableReadReset() {
        var badge = DockBadgeBaseline()
        XCTAssertFalse(badge.observe(DockBadge(label: "12")))
        XCTAssertFalse(badge.observe(.count(5)))
        XCTAssertTrue(badge.observe(.count(6)))
        XCTAssertFalse(badge.observe(.count(6)))
        XCTAssertFalse(badge.observe(nil))
        XCTAssertFalse(badge.observe(.count(20)))
        XCTAssertFalse(badge.observe(DockBadge(label: "0")))
        XCTAssertTrue(badge.observe(DockBadge(label: "•")))
        XCTAssertFalse(badge.observe(.mark))
        XCTAssertFalse(badge.observe(.count(3))) // no comparable count for the dot
        XCTAssertEqual(DockBadge(label: "99+"), .count(99))
    }

    func testWindowPollingRateTracksVideoDemandAndPreservesPausedInput() {
        var demand = FrameDemand(fps: 30)
        XCTAssertEqual(CaptureSource.WindowPollingRate(demand: demand, viewOnly: false).interval, 1)
        demand.viewport = (vw: 1280, vh: 720, dpr: 1)
        XCTAssertEqual(CaptureSource.WindowPollingRate(demand: demand, viewOnly: false).interval, 0.2)
        XCTAssertEqual(CaptureSource.WindowPollingRate(demand: demand, viewOnly: true).interval, 1)
        demand.h264Clients = 1
        XCTAssertEqual(CaptureSource.WindowPollingRate(demand: demand, viewOnly: true).interval, 0.2)
        demand.h264Clients = 0
        demand.jpegClients = 1
        XCTAssertEqual(CaptureSource.WindowPollingRate(demand: demand, viewOnly: true).interval, 0.2)
    }

    private let display = CGRect(x: 0, y: 0, width: 2000, height: 1000)

    func testBuildSplitsTargetAndForeignWindowsAndKeepsTheOrder() {
        let raw = [
            RawWindow(id: 1, pid: 99, layer: 0, rect: CGRect(x: 0, y: 0, width: 500, height: 500)),          // foreign, in front
            RawWindow(id: 2, pid: 10, layer: 0, rect: CGRect(x: 100, y: 100, width: 640, height: 480)),      // target
            RawWindow(id: 3, pid: 11, layer: 101, rect: CGRect(x: 200, y: 200, width: 120, height: 80)),     // helper's popup
            RawWindow(id: 4, pid: 10, layer: 25, rect: CGRect(x: 1900, y: 0, width: 30, height: 24)),        // status item
            RawWindow(id: 5, pid: 10, layer: -1, rect: CGRect(x: 0, y: 0, width: 300, height: 300)),         // below the desktop
            RawWindow(id: 6, pid: 10, layer: 0, rect: CGRect(x: 0, y: 0, width: 640, height: 480), alpha: 0), // invisible
            RawWindow(id: 7, pid: 10, layer: 0, rect: CGRect(x: 0, y: 0, width: 1, height: 1)),               // too small
        ]
        let snapshot = WindowTracker.build(raw: raw, group: [10, 11], displays: [display], classifier: UnguardedClassifier(), now: 42)
        XCTAssertEqual(snapshot.takenAt, 42)
        XCTAssertEqual(snapshot.all.map(\.id), [1, 2, 3, 4, 5, 6, 7], "every window, front to back")
        XCTAssertEqual(snapshot.all.first?.cls, .foreign)
        XCTAssertEqual(snapshot.target.map(\.id), [2, 3], "the group's eligible windows")
        XCTAssertEqual(snapshot.ownerPids.first, 99)
        XCTAssertEqual(snapshot.targetDisplay, display)
    }

    func testATargetWindowOverMostOfTheDisplayOnAHighLayerIsAnOverlay() {
        let raw = [
            RawWindow(id: 1, pid: 10, layer: 3, rect: CGRect(x: 0, y: 0, width: 2000, height: 1000)),
            RawWindow(id: 2, pid: 10, layer: 0, rect: CGRect(x: 0, y: 0, width: 2000, height: 1000)),
            RawWindow(id: 3, pid: 10, layer: 3, rect: CGRect(x: 0, y: 0, width: 400, height: 300)),
        ]
        let snapshot = WindowTracker.build(raw: raw, group: [10], displays: [display], classifier: UnguardedClassifier(), now: 0)
        XCTAssertEqual(snapshot.target.first { $0.id == 1 }?.cls, .overlay)
        XCTAssertNotEqual(snapshot.target.first { $0.id == 2 }?.cls, .overlay, "a maximised normal window is not an overlay")
        XCTAssertNotEqual(snapshot.target.first { $0.id == 3 }?.cls, .overlay, "a small window on that layer is not one")
    }

    func testTheDisplayIsTheOneThatHoldsMostOfTheWindows() {
        let left = CGRect(x: 0, y: 0, width: 1000, height: 800), right = CGRect(x: 1000, y: 0, width: 1000, height: 800)
        let mostlyRight = CGRect(x: 900, y: 100, width: 600, height: 400)
        XCTAssertEqual(WindowTracker.display(holding: [mostlyRight], displays: [left, right]), right)
        XCTAssertEqual(WindowTracker.display(holding: [CGRect(x: 10, y: 10, width: 100, height: 100)], displays: [left, right]), left)
        XCTAssertNil(WindowTracker.display(holding: [mostlyRight], displays: []))
    }
}

final class StallPolicyTests: XCTestCase {
    func testAProbeNeedsAWatcherARunningStreamAndTenSilentSeconds() {
        var policy = StallPolicy()
        XCTAssertFalse(policy.shouldProbe(now: 100, watching: false, running: true, lastSampleAt: 50, runningSince: 40))
        XCTAssertFalse(policy.shouldProbe(now: 100, watching: true, running: false, lastSampleAt: 50, runningSince: 40))
        XCTAssertFalse(policy.shouldProbe(now: 59, watching: true, running: true, lastSampleAt: 50, runningSince: 40), "9 s of silence")
        XCTAssertFalse(policy.shouldProbe(now: 100, watching: true, running: true, lastSampleAt: 50, runningSince: 95),
                       "the stream was restarted 5 s ago")
        XCTAssertTrue(policy.shouldProbe(now: 60, watching: true, running: true, lastSampleAt: 50, runningSince: 40))
        XCTAssertTrue(policy.inFlight)
        XCTAssertFalse(policy.shouldProbe(now: 70, watching: true, running: true, lastSampleAt: 50, runningSince: 40), "single flight")
        policy.finished()
        XCTAssertFalse(policy.shouldProbe(now: 64, watching: true, running: true, lastSampleAt: 50, runningSince: 40), "at most one per 5 s")
        XCTAssertTrue(policy.shouldProbe(now: 65, watching: true, running: true, lastSampleAt: 50, runningSince: 40))
    }

    func testThreeRestartsPerTenMinutes() {
        var policy = StallPolicy()
        XCTAssertTrue(policy.allowRestart(now: 0))
        XCTAssertTrue(policy.allowRestart(now: 10))
        XCTAssertTrue(policy.allowRestart(now: 20))
        XCTAssertFalse(policy.allowRestart(now: 30), "the budget is spent")
        XCTAssertFalse(policy.allowRestart(now: 599))
        XCTAssertTrue(policy.allowRestart(now: 601), "the first one is older than ten minutes")
    }

    func testAStreamThatRunsButNeverDeliveredIsNoticedAfterTwoSeconds() {
        let policy = StallPolicy()
        XCTAssertFalse(policy.neverDelivered(now: 11, watching: true, running: true, lastSampleAt: nil, runningSince: 10))
        XCTAssertTrue(policy.neverDelivered(now: 12, watching: true, running: true, lastSampleAt: nil, runningSince: 10))
        XCTAssertTrue(policy.neverDelivered(now: 12, watching: true, running: true, lastSampleAt: 9, runningSince: 10),
                      "a sample of the stream before does not count")
        XCTAssertFalse(policy.neverDelivered(now: 30, watching: true, running: true, lastSampleAt: 10.5, runningSince: 10),
                       "it delivered once: silence afterwards is the probe's business")
        XCTAssertFalse(policy.neverDelivered(now: 30, watching: false, running: true, lastSampleAt: nil, runningSince: 10))
        XCTAssertFalse(policy.neverDelivered(now: 30, watching: true, running: false, lastSampleAt: nil, runningSince: 10))
        XCTAssertFalse(policy.neverDelivered(now: 30, watching: true, running: true, lastSampleAt: nil, runningSince: nil))
    }
}

final class SessionStateTests: XCTestCase {
    func testLockDetectionFailsClosedAndLockedWinsOverTheRest() {
        func state(_ dictionary: Bool, _ notification: Bool, console: Bool = true, asleep: Bool = false) -> HostSessionState {
            SessionMonitor.combine(dictionaryLocked: dictionary, notificationLocked: notification, onConsole: console, displayAsleep: asleep)
        }
        XCTAssertEqual(state(false, false), .ok)
        XCTAssertEqual(state(true, false), .locked, "the session dictionary alone")
        XCTAssertEqual(state(false, true), .locked, "the notification alone")
        XCTAssertEqual(state(true, true, console: false, asleep: true), .locked)
        XCTAssertEqual(state(false, false, console: false), .offConsole)
        XCTAssertEqual(state(false, false, console: false, asleep: true), .offConsole)
        XCTAssertEqual(state(false, false, asleep: true), .displayAsleep)
    }

    func testOtherInstancesAreProcessesOfTheSameExecutableWithoutThisOne() throws {
        XCTAssertEqual(SystemState.otherInstances(executablePath: "/no/such/executable-\(UUID().uuidString)"), [])
        XCTAssertEqual(SystemState.otherInstances(executablePath: nil), [])
        let own = try XCTUnwrap(SystemState.ownExecutablePath())
        XCTAssertTrue(own.hasPrefix("/"))
        XCTAssertFalse(SystemState.otherInstances(executablePath: own).contains(getpid()), "this process is not another instance")
    }
}

final class TargetKindTests: XCTestCase {
    private func bundle(frameworks: [String]) throws -> URL {
        let root = URL(fileURLWithPath: Fixtures.temporaryDirectory(self)).appendingPathComponent("Some.app")
        for path in frameworks {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Contents/Frameworks/" + path),
                                                    withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        return root
    }

    func testTheKindComesFromTheFrameworksInTheBundle() throws {
        XCTAssertEqual(TargetResolver.kind(bundleURL: nil, bundleId: nil), .appkit)
        XCTAssertEqual(TargetResolver.kind(bundleURL: try bundle(frameworks: []), bundleId: "com.example.plain"), .appkit)
        XCTAssertEqual(TargetResolver.kind(bundleURL: try bundle(frameworks: ["Electron Framework.framework"]), bundleId: nil), .chromium)
        XCTAssertEqual(TargetResolver.kind(bundleURL: try bundle(frameworks: ["Chromium Embedded Framework.framework"]), bundleId: nil),
                       .chromium)
        XCTAssertEqual(TargetResolver.kind(bundleURL: try bundle(frameworks: ["Example Browser Framework.framework/Helpers"]),
                                           bundleId: nil), .chromium, "a Chromium browser's framework holds its helpers")
        XCTAssertEqual(TargetResolver.kind(bundleURL: try bundle(frameworks: ["Example Framework.framework"]), bundleId: nil), .appkit,
                       "a framework with that name pattern but no helpers")
        XCTAssertEqual(TargetResolver.kind(bundleURL: try bundle(frameworks: ["QtCore.framework"]), bundleId: nil), .qt)
    }

    func testAPidThatDoesNotExistResolvesToNothing() {
        XCTAssertNil(TargetResolver(target: "pid:999999").resolve())
        XCTAssertNil(TargetResolver(target: "No Such App \(UUID().uuidString)").resolve())
    }
}

// MARK: - Pipeline

final class VideoPipelineTests: XCTestCase {
    private func makePipeline() throws -> (VideoPipeline, Locked<[EncodedFrame]>) {
        try XCTSkipUnless(H264Encoder.probe().available, "no H.264 encoder on this machine")
        let pipeline = VideoPipeline(queue: DispatchQueue(label: "test.pipeline"), clock: SystemClock())
        let frames = Locked<[EncodedFrame]>([])
        pipeline.onFrame = { frame in frames.withLock { $0.append(frame) } }
        return (pipeline, frames)
    }

    private func captured(_ ts: Double, width: Int = 320, height: Int = 240, generation: Int = 0, mask: [CGRect] = [],
                          shade: UInt8 = 90) -> CapturedFrame {
        CapturedFrame(pixelBuffer: Pixels.nv12(width: width, height: height) { x, _ in x < width / 2 ? shade : 200 },
                      contentTsMs: ts, geometry: Pixels.geometry(width: width, height: height), maskRects: mask, generation: generation)
    }

    private func h264(_ frames: Locked<[EncodedFrame]>) -> [EncodedFrame] { frames.value.filter { $0.format.codec == .h264 } }
    private func jpeg(_ frames: Locked<[EncodedFrame]>) -> [EncodedFrame] { frames.value.filter { $0.format.codec == .jpeg } }

    func testNothingIsEncodedWithoutDemand() throws {
        let (pipeline, frames) = try makePipeline()
        pipeline.submit(captured(1))
        pipeline.queue.sync {}
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(frames.value.isEmpty)
        XCTAssertEqual(pipeline.stats.h264Out + pipeline.stats.jpegOut, 0)
    }

    func testTheFirstH264FrameIsAKeyframeWithAGeometryThatCanBeLookedUp() throws {
        let (pipeline, frames) = try makePipeline()
        pipeline.setDemand(.init(h264: true))
        pipeline.submit(captured(10))
        waitUntil("a frame") { !self.h264(frames).isEmpty }
        let first = h264(frames)[0]
        XCTAssertTrue(first.flags.contains(.key))
        XCTAssertFalse(first.flags.contains(.refresh))
        XCTAssertEqual(first.captureTsMs, 10)
        XCTAssertEqual(first.format.width, 320)
        XCTAssertEqual(first.geometry.k, 2)
        XCTAssertEqual(first.geometry.stageSize, CGSize(width: 160, height: 120))
        XCTAssertEqual(pipeline.currentGeometryId, first.geometry.id)
        XCTAssertEqual(pipeline.geometry(for: first.geometry.id)?.stage.origin, CGPoint(x: 100, y: 50))
        XCTAssertNil(pipeline.geometry(for: first.geometry.id &+ 1000))
        pipeline.setDemand(.init())
    }

    func testAStillPictureIsRefreshedFiveTimesAndThenTheStreamIsQuiet() throws {
        let (pipeline, frames) = try makePipeline()
        pipeline.setDemand(.init(h264: true))
        pipeline.submit(captured(10))
        waitUntil("the refreshes", timeout: 6) { self.h264(frames).filter { $0.flags.contains(.refresh) }.count >= SettlePlan.refreshCount }
        Thread.sleep(forTimeInterval: 0.6)
        let all = h264(frames)
        let refreshes = all.filter { $0.flags.contains(.refresh) }
        XCTAssertEqual(refreshes.count, SettlePlan.refreshCount, "no refresh after the fifth")
        XCTAssertTrue(refreshes.allSatisfy { !$0.flags.contains(.key) && $0.captureTsMs == 10 }, "same content, not keyframes")
        XCTAssertEqual(all.filter { $0.flags.contains(.key) }.count, 1)
        XCTAssertEqual(pipeline.stats.h264Refreshes, SettlePlan.refreshCount)
        pipeline.setDemand(.init())
    }

    func testFramesOfAnOlderCaptureGenerationAreDiscardedAfterAReset() throws {
        let (pipeline, frames) = try makePipeline()
        pipeline.setDemand(.init(h264: true))
        pipeline.reset(before: 5)
        pipeline.submit(captured(1, generation: 4))
        pipeline.queue.sync {}
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(frames.value.isEmpty, "a frame that was on its way when the stream was restarted")
        XCTAssertEqual(pipeline.stats.framesStale, 1)
        pipeline.submit(captured(2, generation: 5))
        waitUntil("a frame of the new generation") { !self.h264(frames).isEmpty }
        XCTAssertEqual(h264(frames)[0].captureTsMs, 2)
        pipeline.setDemand(.init())
    }

    func testAKeyframeRequestThatArrivesBeforeTheDemandIsRemembered() throws {
        let (pipeline, frames) = try makePipeline()
        pipeline.setDemand(.init(h264: true))
        pipeline.submit(captured(1))
        waitUntil("the first frame") { !self.h264(frames).isEmpty }
        // The last H.264 client leaves and a new one joins: its request can overtake the demand.
        pipeline.setDemand(.init())
        pipeline.queue.sync {}
        let before = h264(frames).count
        pipeline.requestKeyframe(codec: .h264)
        pipeline.setDemand(.init(h264: true))
        pipeline.submit(captured(2, shade: 30))
        waitUntil("a frame for the new client") { self.h264(frames).count > before }
        XCTAssertTrue(h264(frames)[before].flags.contains(.key), "the new client's first frame is a keyframe")
        pipeline.setDemand(.init())
    }

    func testAClientOfTheOtherCodecJoiningAStillStreamGetsTheStoredPicture() throws {
        let (pipeline, frames) = try makePipeline()
        pipeline.setDemand(.init(h264: true))
        pipeline.submit(captured(7))
        waitUntil("the H.264 frame") { !self.h264(frames).isEmpty }
        XCTAssertTrue(jpeg(frames).isEmpty)
        // No new capture: the window is still. The JPEG client must not wait for one.
        pipeline.requestKeyframe(codec: .jpeg)
        pipeline.setDemand(.init(h264: true, jpegCaps: [0]))
        waitUntil("a JPEG picture of the stored frame") { !self.jpeg(frames).isEmpty }
        let picture = jpeg(frames)[0]
        XCTAssertEqual(picture.captureTsMs, 7)
        XCTAssertTrue(picture.flags.contains(.key))
        XCTAssertEqual(Array([UInt8](picture.payload).prefix(2)), [0xff, 0xd8])
        XCTAssertEqual(picture.format.width, 320)
        pipeline.setDemand(.init())
    }

    func testJpegClientsWithDifferentCapsGetOnePictureEach() throws {
        let (pipeline, frames) = try makePipeline()
        pipeline.setDemand(.init(jpegCaps: [0, 160]))
        pipeline.submit(captured(3))
        waitUntil("two pictures") { self.jpeg(frames).count >= 2 }
        let first = jpeg(frames).prefix(2)
        XCTAssertEqual(Set(first.map(\.sizeCap)), [0, 160])
        XCTAssertEqual(first.first { $0.sizeCap == 160 }?.format.width, 160)
        XCTAssertEqual(first.first { $0.sizeCap == 0 }?.format.width, 320)
        pipeline.setDemand(.init())
    }

    func testAMaskedFrameIsFlaggedAndCounted() throws {
        let (pipeline, frames) = try makePipeline()
        pipeline.setDemand(.init(jpegCaps: [0]))
        pipeline.submit(captured(4, mask: [CGRect(x: 0, y: 0, width: 320, height: 240)]))
        waitUntil("the masked picture") { !self.jpeg(frames).isEmpty }
        XCTAssertTrue(jpeg(frames)[0].flags.contains(.masked))
        XCTAssertEqual(pipeline.stats.masked, 1)
        pipeline.setDemand(.init())
    }

    func testWithNoStoredPictureAKeyframeRequestAsksTheGateForAFrame() throws {
        let (pipeline, _) = try makePipeline()
        let asked = Locked(0)
        pipeline.onNeedFrame = { asked.withLock { $0 += 1 } }
        pipeline.setDemand(.init(h264: true))
        pipeline.requestKeyframe(codec: .h264)
        waitUntil("the request for a frame") { asked.value == 1 }
        pipeline.setDemand(.init())
    }
}

// MARK: - doctor, list-apps

final class CaptureDoctorTests: XCTestCase {
    private let granted = SystemState.Permissions(capture: true, accessibility: true, postEvents: true)

    private func checks(_ facts: DoctorCommand.CaptureFacts, permissions: SystemState.Permissions? = nil) -> [String: DoctorCommand.Check] {
        var report = DoctorCommand.Report()
        DoctorCommand.addCaptureChecks(facts, permissions: permissions ?? granted, to: &report)
        return Dictionary(report.checks.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func testAReachableCaptureServiceAndAnEncoder() {
        var facts = DoctorCommand.CaptureFacts()
        facts.content = .reachable(displays: 1, applications: 12)
        facts.encoder = (true, true)
        facts.session = .ok
        facts.displays = 1
        facts.target = .init(running: true, kind: .appkit, processes: 2, windows: 3, shareable: true)
        let found = checks(facts)
        XCTAssertEqual(found["capture"]?.level, .ok)
        XCTAssertEqual(found["h264-encoder"]?.level, .ok)
        XCTAssertEqual(found["target"]?.level, .ok)
        XCTAssertTrue(found["target"]?.detail.contains("3 windows") ?? false)
        XCTAssertEqual(found["session"]?.level, .ok)
        XCTAssertNil(found["other-instances"])
        XCTAssertNil(found["displays"])
    }

    func testProblemsAreNamed() {
        var facts = DoctorCommand.CaptureFacts()
        facts.content = .failed("timeout")
        facts.encoder = (false, nil)
        facts.session = .locked
        facts.displays = 2
        facts.otherInstances = 1
        facts.target = .init(running: false)
        let found = checks(facts)
        XCTAssertEqual(found["capture"]?.level, .fail)
        XCTAssertEqual(found["h264-encoder"]?.level, .warn, "clients fall back to JPEG")
        XCTAssertEqual(found["session"]?.level, .warn)
        XCTAssertEqual(found["displays"]?.level, .warn)
        XCTAssertEqual(found["other-instances"]?.level, .warn)
        XCTAssertTrue(found["other-instances"]?.detail.contains("copy of the executable") ?? false)
        XCTAssertEqual(found["target"]?.level, .info, "a target that is not running is not an error")
        let missing = checks(DoctorCommand.CaptureFacts(), permissions: .init(capture: false, accessibility: true, postEvents: true))
        XCTAssertEqual(missing["capture"]?.level, .fail)
    }

    func testTheReportCarriesTheCaptureChecksWithoutChangingTheExitCode() throws {
        let path = Fixtures.temporaryDirectory(self)
        try StateDirectory(path: path).writeAuth(Fixtures.storedAuth())
        var facts = DoctorCommand.CaptureFacts()
        facts.content = .failed("timeout")
        let flags = try ArgParser.parse(["doctor"]).flags
        let report = DoctorCommand.report(flags: flags, environment: ["KEYHOLE_STATE_DIR": path], permissions: granted,
                                          selfResponsible: true, capture: facts)
        XCTAssertEqual(report.exitCode, 0, "section 11 has no exit code for it")
        XCTAssertEqual(report.checks.first { $0.name == "capture" }?.level, .fail)
        let plain = DoctorCommand.report(flags: flags, environment: ["KEYHOLE_STATE_DIR": path], permissions: granted, selfResponsible: true)
        XCTAssertEqual(plain.checks.first { $0.name == "capture" }?.detail, "not checked")
    }

    func testListAppsLines() {
        let entries = [
            ListAppsCommand.Entry(bundleId: "com.example.editor", name: "Editor", pid: 20, windows: 0, kind: .appkit),
            ListAppsCommand.Entry(bundleId: "com.example.editor", name: "Editor", pid: 21, windows: 2, kind: .appkit),
            ListAppsCommand.Entry(bundleId: nil, name: "tool", pid: 30, windows: 1, kind: .appkit),
            ListAppsCommand.Entry(bundleId: "com.apple.Terminal", name: "Terminal", pid: 40, windows: 1, kind: .appkit),
        ]
        let lines = ListAppsCommand.lines(entries)
        XCTAssertEqual(lines.count, 3, "one line per application")
        XCTAssertEqual(lines[0], "com.apple.Terminal\tTerminal\tpid:40\twindows=1\tappkit\tfull-access")
        XCTAssertEqual(lines[1], "com.example.editor\tEditor\tpid:21\twindows=2\tappkit", "the process that has the windows")
        XCTAssertEqual(lines[2], "pid:30\ttool\tpid:30\twindows=1\tappkit")
    }
}
