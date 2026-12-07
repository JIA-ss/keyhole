import XCTest
import CoreGraphics
import CoreVideo
import KeyholeCore
@testable import KeyholeHost

/// Regression tests written by the capture and video review. Each one states a defect found by
/// reading the code; none of them captures a screen, opens a window or needs a permission.
///
/// The failing assertions sit behind `XCTExpectFailure`, so the suite stays green while the defect
/// exists. When a defect is fixed its test reports "expected failure did not occur": remove the
/// `XCTExpectFailure` line of that test then.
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
        XCTExpectFailure("WindowTracker.build drops layer 25 windows from `target`, the only list the gate masks from")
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
        XCTExpectFailure("the pipeline keeps `rate` across H.264 sessions; only `rateSize` is cleared")
        XCTAssertEqual(pipeline.stats.kbps, ceiling.kbps, "the new session starts at the configured bitrate")
        XCTAssertEqual(pipeline.stats.deliveredFps, 30, "and at the configured frame rate")
        pipeline.setDemand(.init())
    }
}
