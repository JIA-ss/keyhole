import XCTest
import CoreGraphics
import CoreVideo
import KeyholeCore
@testable import KeyholeHost

/// Regression tests written by the capture and video review. Each one states a defect found by
/// reading the code; none of them captures a screen, opens a window or needs a permission. They
/// were committed as reproductions behind `XCTExpectFailure` and are plain tests since the fixes.
final class CaptureReviewTests: XCTestCase {
    private let display = CGRect(x: 0, y: 0, width: 2000, height: 1000)

    /// The frame gate (`CaptureSource.gate`, step 4) takes the rectangles to black out from
    /// `snapshot.target`. `WindowTracker.build` leaves every window on layer 25 out of that list
    /// (meant for menu-bar status items), so a target-owned window on layer 25 that covers the
    /// display, classified `overlay`, is never masked, although ScreenCaptureKit captures it like
    /// any other window of the application. Layer 25 is `NSWindow.Level.statusBar`, a usual level
    /// for "always on top" overlays such as an in-app screenshot tool showing a frozen picture of
    /// the whole desktop (design 6.6).
    ///
    /// If the fix gives the gate another list than `target` to mask from, point this test at it.
    func testAnOverlayOnTheStatusItemLayerIsStillAmongTheWindowsTheGateMasks() {
        let raw = [
            RawWindow(id: 1, pid: 10, layer: 25, rect: display),                                           // full-display overlay
            RawWindow(id: 2, pid: 10, layer: 0, rect: CGRect(x: 100, y: 100, width: 640, height: 480)),   // main window
            RawWindow(id: 3, pid: 10, layer: 25, rect: CGRect(x: 1900, y: 0, width: 30, height: 24)),     // a real status item
        ]
        let snapshot = WindowTracker.build(raw: raw, group: [10], displays: [display], classifier: UnguardedClassifier(), now: 0)
        XCTAssertEqual(snapshot.all.first { $0.id == 1 }?.cls, .overlay, "the CoreGraphics rule sees the overlay")

        // What the gate does with the snapshot.
        let stage = CGRect(x: 100, y: 100, width: 640, height: 480)
        let masked = snapshot.target.filter { $0.rect.intersects(stage) }
            .filter { WindowRules.needsMask(cls: $0.cls, rect: $0.rect, maskFilePanels: false) }
        XCTAssertEqual(masked.map(\.id), [1], "an overlay window over the stage has to be blacked out whatever its layer is")

        // The status item itself must still not stretch the stage.
        XCTAssertEqual(StagePlanner.desiredStage(windows: snapshot.target, display: display), stage)
    }

    /// `VideoPipeline` keeps its `RateAdapt` value when the last H.264 client leaves (only
    /// `rateSize` is cleared), and `setCeiling` never raises `current`. A session that ended
    /// congested (300 kbit/s, 5 fps) therefore hands its floor to the next client, on whatever
    /// link, who then waits out the 3 s hold and the 5% steps before the picture is usable.
    func testANewH264SessionDoesNotInheritTheRateOfTheCongestedOneBeforeIt() throws {
        try XCTSkipUnless(H264Encoder.probe().available, "no H.264 encoder on this machine")
        let pipeline = VideoPipeline(queue: DispatchQueue(label: "test.review.pipeline"), clock: SystemClock())
        let frames = Locked<[EncodedFrame]>([])
        pipeline.onFrame = { frame in frames.withLock { $0.append(frame) } }
        func frame(_ ts: Double, shade: UInt8) -> CapturedFrame {
            CapturedFrame(pixelBuffer: Pixels.nv12(width: 320, height: 240) { x, _ in x < 160 ? shade : 200 },
                          contentTsMs: ts, geometry: Pixels.geometry(width: 320, height: 240))
        }

        pipeline.setDemand(.init(h264: true))
        pipeline.submit(frame(1, shade: 90))
        waitUntil("the first frame") { !frames.value.isEmpty }
        let ceiling = pipeline.stats
        XCTAssertGreaterThan(ceiling.kbps, RateAdapt.floorKbps)
        XCTAssertEqual(ceiling.deliveredFps, 30)

        // A congested client drives the rate to the floor.
        for _ in 0..<12 { pipeline.flowFeedback(ewmaMs: 2000, unacked: 40) }
        pipeline.queue.sync {}
        XCTAssertEqual(pipeline.stats.kbps, RateAdapt.floorKbps)
        XCTAssertEqual(pipeline.stats.deliveredFps, RateAdapt.minFps)

        // It leaves; later somebody else connects.
        pipeline.setDemand(.init())
        pipeline.queue.sync {}
        let before = frames.value.count
        pipeline.requestKeyframe(codec: .h264)
        pipeline.setDemand(.init(h264: true))
        pipeline.submit(frame(2, shade: 30))
        waitUntil("a frame for the new client") { frames.value.count > before }
        pipeline.queue.sync {}
        XCTAssertEqual(pipeline.stats.kbps, ceiling.kbps, "the new session starts at the configured bitrate")
        XCTAssertEqual(pipeline.stats.deliveredFps, 30, "and at the configured frame rate")
        pipeline.setDemand(.init())
    }

    /// Review finding: after a VideoToolbox error the session was kept and fed again. Every error
    /// now closes the session; the next frame comes from a new one and is a keyframe. Three errors
    /// in a row are reported to the owner of the pipeline, and a frame that comes out ends the row.
    func testAnEncoderErrorRebuildsTheSessionAndRepeatedErrorsAreReported() throws {
        try XCTSkipUnless(H264Encoder.probe().available, "no H.264 encoder on this machine")
        let pipeline = VideoPipeline(queue: DispatchQueue(label: "test.review.encoder"), clock: SystemClock())
        let frames = Locked<[EncodedFrame]>([])
        let gaveUp = Locked(0)
        pipeline.onFrame = { frame in frames.withLock { $0.append(frame) } }
        pipeline.onEncoderGaveUp = { gaveUp.withLock { $0 += 1 } }
        func frame(_ ts: Double, shade: UInt8) -> CapturedFrame {
            CapturedFrame(pixelBuffer: Pixels.nv12(width: 320, height: 240) { x, _ in x < 160 ? shade : 200 },
                          contentTsMs: ts, geometry: Pixels.geometry(width: 320, height: 240))
        }
        pipeline.setDemand(.init(h264: true))
        pipeline.submit(frame(1, shade: 90))
        waitUntil("the first frame") { !frames.value.isEmpty }
        pipeline.submit(frame(2, shade: 60))
        waitUntil("a delta frame") { frames.value.count >= 2 }
        XCTAssertFalse(frames.value[1].flags.contains(.key))

        // The encoder reports an error for a frame.
        var before = frames.value.count
        pipeline.simulateEncoderError(-12903)
        pipeline.queue.sync {}
        XCTAssertEqual(pipeline.stats.encodeErrors, 1)
        // Without any new capture the stored picture comes again, as a keyframe of a new session.
        waitUntil("a keyframe after the error") { frames.value.count > before }
        XCTAssertTrue(frames.value[before].flags.contains(.key), "a rebuilt session starts with a keyframe")
        XCTAssertEqual(gaveUp.value, 0)

        // Three in a row, with nothing coming out in between.
        pipeline.queue.sync {
            for _ in 0..<VideoPipeline.encoderFailureLimit { pipeline.simulateEncoderError(-12911) }
        }
        pipeline.queue.sync {}
        pipeline.queue.sync {}
        XCTAssertEqual(gaveUp.value, 1, "reported once")
        before = frames.value.count
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(frames.value.count, before, "no new session is tried at once after repeated failures")
        // The owner moves the clients to JPEG: the H.264 session ends, and a later one starts clean.
        pipeline.setDemand(.init())
        pipeline.setDemand(.init(h264: true))
        pipeline.requestKeyframe(codec: .h264)
        pipeline.submit(frame(3, shade: 30))
        waitUntil("a frame of the next session") { frames.value.count > before }
        XCTAssertTrue(frames.value[before].flags.contains(.key))
        pipeline.setDemand(.init())
    }

    // MARK: Mask timing (review: the 150 ms unmask delay, masks on a still screen)

    private let overlay = CGRect(x: 0, y: 0, width: 2000, height: 1000)

    /// 5 frames per second. A frame composited while a full-screen overlay was up reaches the gate
    /// after the overlay closed: the list no longer has the overlay, the frame still shows it. It
    /// is masked; nothing un-masks it later; the first picture that may be shown is one whose
    /// content is newer than the list that lacked the overlay.
    func testAFrameThatMayPredateTheClosingOfAnOverlayStaysMasked() {
        var masks = MaskPlanner()
        masks.observe(needed: [overlay], listAt: 10.00)
        XCTAssertEqual(masks.rects(contentAt: 9.99), [overlay])
        // Composited at 10.185 with the overlay; the overlay closes at 10.19; the gate reads the list at 10.20.
        masks.observe(needed: [], listAt: 10.20)
        XCTAssertEqual(masks.rects(contentAt: 10.185), [overlay], "this frame may show the overlay")
        masks.passed(contentAt: 10.185)
        XCTAssertTrue(masks.holding(at: 10.25), "150 ms later a picture taken now is still not trusted, and the old one is never shown")
        // The next frame of a 5 fps stream.
        XCTAssertEqual(masks.rects(contentAt: 10.385), [], "content well after the list without the overlay")
        masks.passed(contentAt: 10.385)
        XCTAssertFalse(masks.holding(at: 10.39))
        XCTAssertTrue(masks.holds.isEmpty)
        // A frame without a usable time is as old as can be.
        masks.observe(needed: [overlay], listAt: 11)
        masks.observe(needed: [], listAt: 11.2)
        XCTAssertEqual(masks.rects(contentAt: nil), [overlay])
    }

    func testAWindowThatMovedIsMaskedAtBothPlacesUntilThePictureIsNewer() {
        var masks = MaskPlanner()
        let a = CGRect(x: 0, y: 0, width: 900, height: 700), b = CGRect(x: 300, y: 0, width: 900, height: 700)
        masks.observe(needed: [a], listAt: 1)
        masks.observe(needed: [b], listAt: 2)
        XCTAssertEqual(masks.rects(contentAt: 1.95), [b, a])
        XCTAssertEqual(masks.rects(contentAt: 2.0 + MaskPlanner.margin + 0.01), [b])
        // Many windows coming and going do not grow the list without bound, and nothing is forgotten.
        for i in 0..<40 {
            masks.observe(needed: [CGRect(x: CGFloat(i * 10), y: 0, width: 800, height: 700)], listAt: 3)
        }
        XCTAssertLessThanOrEqual(masks.holds.count, MaskPlanner.maxHolds)
        let held = masks.rects(contentAt: 2.99).reduce(CGRect.null) { $0.union($1) }
        XCTAssertTrue(held.contains(CGRect(x: 0, y: 0, width: 800, height: 700)))
        masks.reset()
        XCTAssertEqual(masks.rects(contentAt: nil), [])
    }

    // MARK: Restarts (review: the budget was given back by every successful start)

    func testAStreamThatStartsAndStopsRightAwayUsesTheRestartBudgetUp() {
        var budget = RestartBudget()
        // Starts fine, is stopped by the system half a second later, every time.
        XCTAssertEqual(budget.next(ranFor: 0.5, deliveredSample: true), .restart(after: 0.5))
        XCTAssertEqual(budget.next(ranFor: 0.5, deliveredSample: true), .restart(after: 1))
        XCTAssertEqual(budget.next(ranFor: 0.5, deliveredSample: true), .restart(after: 2))
        XCTAssertEqual(budget.next(ranFor: 0.5, deliveredSample: true), .failed(retryAfter: 30))
        XCTAssertEqual(budget.next(ranFor: nil, deliveredSample: false), .failed(retryAfter: 30), "and stays failed, one try per 30 s")
        // Running long without ever delivering a sample is not a recovery either.
        XCTAssertEqual(budget.next(ranFor: 60, deliveredSample: false), .failed(retryAfter: 30))
        // A stream that ran and delivered gives the budget back.
        XCTAssertEqual(budget.next(ranFor: RestartBudget.stableAfter, deliveredSample: true), .restart(after: 0.5))
        budget.reset()
        XCTAssertEqual(budget.attempt, 0)
    }
}
