import XCTest
import CoreGraphics
@testable import KeyholeCore

final class AckWindowTests: XCTestCase {
    func testCumulativeAcks() {
        var w = AckWindow()
        XCTAssertEqual(w.unacked, 0)
        XCTAssertNil(w.lastAcked)
        for seq: UInt32 in 1...5 { w.sent(seq) }
        XCTAssertEqual(w.unacked, 5)
        XCTAssertEqual(w.ack(3), .success(3), "one ack covers frames 1, 2 and 3")
        XCTAssertEqual(w.unacked, 2)
        XCTAssertEqual(w.lastAcked, 3)
        XCTAssertEqual(w.ack(5), .success(2))
        XCTAssertEqual(w.unacked, 0)
    }

    func testRepeatedAckIsHarmless() {
        var w = AckWindow()
        for seq: UInt32 in 1...5 { w.sent(seq) }
        XCTAssertEqual(w.ack(4), .success(4))
        XCTAssertEqual(w.ack(4), .success(0))
        XCTAssertEqual(w.unacked, 1)
    }

    func testAckBeyondLastSentIsRefused() {
        var w = AckWindow()
        XCTAssertEqual(w.ack(1), .failure(.nothingSent))
        w.sent(10)
        w.sent(11)
        XCTAssertEqual(w.ack(12), .failure(.beyondLastSent), "a client cannot open the window by acking the future")
        XCTAssertEqual(w.ack(4_000_000), .failure(.beyondLastSent))
        XCTAssertEqual(w.unacked, 2)
    }

    func testAckMovingBackwardsIsRefused() {
        var w = AckWindow()
        for seq: UInt32 in 10...20 { w.sent(seq) }
        XCTAssertEqual(w.ack(15), .success(6))
        XCTAssertEqual(w.ack(12), .failure(.backwards))
        XCTAssertEqual(w.lastAcked, 15)
        XCTAssertEqual(w.unacked, 5)
    }

    func testAckBeforeTheFirstSentFrameIsRefused() {
        var w = AckWindow()
        w.sent(100)
        w.sent(101)
        XCTAssertEqual(w.ack(99), .failure(.backwards), "seq 99 was never sent on this connection")
        XCTAssertEqual(w.ack(50), .failure(.backwards))
        // Far behind in modular arithmetic.
        XCTAssertEqual(w.ack(100 &- 0x7000_0000), .failure(.backwards))
        XCTAssertEqual(w.unacked, 2)
        XCTAssertEqual(w.ack(100), .success(1))
    }

    func testSequenceNumbersWrap() {
        var w = AckWindow()
        let start = UInt32.max - 2
        for i: UInt32 in 0..<6 { w.sent(start &+ i) }   // ..., max, 0, 1, 2
        XCTAssertEqual(w.unacked, 6)
        XCTAssertEqual(w.ack(UInt32.max), .success(3))
        XCTAssertEqual(w.ack(1), .success(2))
        XCTAssertEqual(w.unacked, 1)
        XCTAssertEqual(w.ack(UInt32.max), .failure(.backwards))
        XCTAssertEqual(w.ack(3), .failure(.beyondLastSent))
    }

    func testFirstSeqZero() {
        var w = AckWindow()
        w.sent(0)
        XCTAssertEqual(w.unacked, 1)
        XCTAssertEqual(w.ack(UInt32.max), .failure(.backwards))
        XCTAssertEqual(w.ack(0), .success(1))
        XCTAssertEqual(w.unacked, 0)
    }

    func testSeqMath() {
        XCTAssertEqual(SeqMath.distance(5, 3), 2)
        XCTAssertEqual(SeqMath.distance(3, 5), -2)
        XCTAssertEqual(SeqMath.distance(1, UInt32.max), 2)
        XCTAssertEqual(SeqMath.distance(UInt32.max, 1), -2)
        XCTAssertTrue(SeqMath.lessOrEqual(UInt32.max, 0))
        XCTAssertTrue(SeqMath.lessOrEqual(7, 7))
        XCTAssertFalse(SeqMath.lessOrEqual(8, 7))
    }
}

final class JPEGFlowTests: XCTestCase {
    func testAtMostTwoFramesBeyondTheCumulativeAck() {
        var flow = JPEGFlow()
        XCTAssertTrue(flow.canSend)
        flow.sent(1)
        XCTAssertTrue(flow.canSend)
        flow.sent(2)
        XCTAssertFalse(flow.canSend, "the tick is skipped")
        XCTAssertEqual(flow.ack(1), .success(1))
        XCTAssertTrue(flow.canSend)
        flow.sent(3)
        XCTAssertFalse(flow.canSend)
        XCTAssertEqual(flow.ack(3), .success(2))
        XCTAssertTrue(flow.canSend)
    }

    func testASilentClientReceivesExactlyTheWindow() {
        var flow = JPEGFlow()
        var sent = 0
        for tick in 0..<1000 where flow.canSend {
            flow.sent(UInt32(tick))
            sent += 1
        }
        XCTAssertEqual(sent, 2)
    }

    func testBogusAcksDoNotOpenTheWindow() {
        var flow = JPEGFlow()
        flow.sent(1)
        flow.sent(2)
        XCTAssertEqual(flow.ack(9), .failure(.beyondLastSent))
        XCTAssertEqual(flow.ack(0), .failure(.backwards))
        XCTAssertFalse(flow.canSend)
    }
}

final class H264FlowTests: XCTestCase {
    func testStartsNeedingAKeyframe() {
        var flow = H264Flow()
        XCTAssertTrue(flow.needKey)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 0), .resumeWithKey)
        XCTAssertEqual(flow.decide(isKey: true, pendingBytes: 0, now: 0), .send)
        flow.sent(seq: 1, isKey: true, now: 0)
        XCTAssertFalse(flow.needKey)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 0.03), .send)
    }

    private func running() -> H264Flow {
        var flow = H264Flow()
        _ = flow.decide(isKey: true, pendingBytes: 0, now: 0)
        flow.sent(seq: 1, isKey: true, now: 0)
        return flow
    }

    func testPendingBytesBackstop() {
        var flow = running()
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 512 * 1024, now: 1), .send, "at the limit is still fine")
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 512 * 1024 + 1, now: 1), .hold)
        XCTAssertTrue(flow.stopped)
        XCTAssertTrue(flow.needKey)
        // Still over: hold.
        XCTAssertEqual(flow.decide(isKey: true, pendingBytes: 600_000, now: 1.5), .hold)
        // Drained: resume, but a delta frame cannot be decoded after the gap.
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 2), .resumeWithKey)
        XCTAssertFalse(flow.stopped)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 2.03), .resumeWithKey, "until the IDR arrives")
        XCTAssertEqual(flow.decide(isKey: true, pendingBytes: 0, now: 2.06), .send)
        flow.sent(seq: 2, isKey: true, now: 2.06)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 2.1), .send)
    }

    func testUnackedFramesBackstop() {
        var flow = running()
        for seq: UInt32 in 2...45 { flow.sent(seq: seq, isKey: false, now: 0.1) }
        XCTAssertEqual(flow.unacked, 45)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 0.2), .send, "45 unacked is the limit, not beyond it")
        flow.sent(seq: 46, isKey: false, now: 0.2)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 0.3), .hold)
        XCTAssertEqual(flow.decide(isKey: true, pendingBytes: 0, now: 0.4), .hold)
        // Acks arrive.
        _ = flow.ack(46, now: 0.5)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 0.6), .resumeWithKey)
    }

    func testResumesAtMostOncePerTwoSeconds() {
        var flow = running()
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 1_000_000, now: 10), .hold)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 10.1), .resumeWithKey)   // first resumption
        flow.sent(seq: 2, isKey: true, now: 10.2)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 1_000_000, now: 10.3), .hold)    // stopped again
        // Drained at once, but the previous resumption was 0.3 s ago.
        XCTAssertEqual(flow.decide(isKey: true, pendingBytes: 0, now: 10.4), .hold)
        XCTAssertEqual(flow.decide(isKey: true, pendingBytes: 0, now: 12.0), .hold)
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 12.1), .resumeWithKey)
    }

    func testAnOscillatingClientCausesAtMostOneKeyframeRequestPerTwoSeconds() {
        var flow = running()
        var seq: UInt32 = 1
        var resumptions = 0
        var wasStopped = false
        // 30 s at 30 fps; the socket is over the limit on every second tick.
        for tick in 0..<900 {
            let now = Double(tick) / 30
            let d = flow.decide(isKey: false, pendingBytes: tick % 2 == 0 ? 2_000_000 : 0, now: now)
            if wasStopped, !flow.stopped { resumptions += 1 }
            wasStopped = flow.stopped
            if d == .resumeWithKey {
                seq += 1
                flow.sent(seq: seq, isKey: true, now: now)
                _ = flow.ack(seq, now: now)
            }
        }
        XCTAssertLessThanOrEqual(resumptions, 16)
        XCTAssertGreaterThanOrEqual(resumptions, 13)
    }

    func testRequireKey() {
        var flow = running()
        flow.requireKey()
        XCTAssertEqual(flow.decide(isKey: false, pendingBytes: 0, now: 1), .resumeWithKey)
        XCTAssertEqual(flow.decide(isKey: true, pendingBytes: 0, now: 1), .send)
    }

    func testAckDelayIsMeasuredFromTheSendStamp() {
        var flow = running()
        flow.sent(seq: 2, isKey: false, now: 1.000)
        flow.sent(seq: 3, isKey: false, now: 1.033)
        guard case .success(let d) = flow.ack(2, now: 1.080) else { return XCTFail() }
        XCTAssertEqual(d ?? -1, 80, accuracy: 1e-6)
        guard case .success(let e) = flow.ack(3, now: 1.100) else { return XCTFail() }
        XCTAssertEqual(e ?? -1, 67, accuracy: 1e-6)
        XCTAssertEqual(flow.unacked, 0)
    }

    func testAckErrorsCarryNoDelay() {
        var flow = running()
        XCTAssertEqual(flow.ack(7, now: 1), .failure(.beyondLastSent))
        flow.sent(seq: 2, isKey: false, now: 1)
        _ = flow.ack(2, now: 1.1)
        XCTAssertEqual(flow.ack(1, now: 1.2), .failure(.backwards))
    }

    func testRingOf256DoesNotReportAStaleStamp() {
        var flow = H264Flow(maxUnacked: 100_000)
        for seq: UInt32 in 1...600 { flow.sent(seq: seq, isKey: seq == 1, now: Double(seq)) }
        // Seq 300 was overwritten in the ring by seq 556: no delay sample, but the ack counts.
        XCTAssertEqual(flow.ack(300, now: 700), .success(nil))
        XCTAssertEqual(flow.unacked, 300)
        guard case .success(let d) = flow.ack(590, now: 700) else { return XCTFail() }
        XCTAssertEqual(d ?? -1, 110_000, accuracy: 1e-3)
    }

    func testLimitsAreTheDesignValues() {
        let flow = H264Flow()
        XCTAssertEqual(flow.maxPendingBytes, 524_288)
        XCTAssertEqual(flow.maxUnacked, 45)
        XCTAssertEqual(flow.resumeInterval, 2)
    }
}

final class RateAdaptTests: XCTestCase {
    func testEWMA() {
        var e = AckDelayEstimator()
        XCTAssertNil(e.ewmaMs)
        e.add(delayMs: 100)
        XCTAssertEqual(e.ewmaMs, 100)
        e.add(delayMs: 200)
        XCTAssertEqual(e.ewmaMs ?? 0, 125, accuracy: 1e-9)   // 0.75 * 100 + 0.25 * 200
        e.add(delayMs: 0)
        XCTAssertEqual(e.ewmaMs ?? 0, 93.75, accuracy: 1e-9)
        e.add(delayMs: .nan)
        e.add(delayMs: -5)
        e.add(delayMs: .infinity)
        XCTAssertEqual(e.ewmaMs ?? 0, 93.75, accuracy: 1e-9)
        e.reset()
        XCTAssertNil(e.ewmaMs)
    }

    func testCongestionCutsBitrateByThirtyPercentPerStep() {
        var rate = RateAdapt(ceilingKbps: 4000, fps: 30)
        XCTAssertEqual(rate.step(ewmaMs: 301, unacked: 0, now: 0), RateAdapt.Target(kbps: 2800, fps: 30))
        XCTAssertEqual(rate.step(ewmaMs: 500, unacked: 0, now: 0.5), RateAdapt.Target(kbps: 1960, fps: 30))
        XCTAssertEqual(rate.step(ewmaMs: 500, unacked: 0, now: 1.0), RateAdapt.Target(kbps: 1372, fps: 30))
    }

    func testUnackedFramesAloneAreCongestion() {
        var rate = RateAdapt(ceilingKbps: 4000, fps: 30)
        XCTAssertNil(rate.step(ewmaMs: 50, unacked: 20, now: 0), "20 is not more than 20")
        XCTAssertEqual(rate.step(ewmaMs: 50, unacked: 21, now: 0.5)?.kbps, 2800)
        XCTAssertEqual(rate.step(ewmaMs: nil, unacked: 21, now: 1.0)?.kbps, 1960)
    }

    func testExactlyAtTheThresholdIsNotCongestion() {
        var rate = RateAdapt(ceilingKbps: 4000, fps: 30)
        XCTAssertNil(rate.step(ewmaMs: 300, unacked: 0, now: 0))
        XCTAssertEqual(rate.current.kbps, 4000)
    }

    func testFloorThenFpsHalving() {
        var rate = RateAdapt(ceilingKbps: 4000, fps: 30)
        var now = 0.0
        var seen: [RateAdapt.Target] = []
        for _ in 0..<20 {
            if let t = rate.step(ewmaMs: 900, unacked: 0, now: now) { seen.append(t) }
            now += 0.5
        }
        XCTAssertEqual(seen.map(\.kbps).min(), 300, "floor 300 kbps")
        XCTAssertEqual(rate.current, RateAdapt.Target(kbps: 300, fps: 5), "minimum 5 fps")
        // fps is touched only once the bitrate is at the floor.
        XCTAssertTrue(seen.filter { $0.kbps > 300 }.allSatisfy { $0.fps == 30 })
        XCTAssertEqual(seen.filter { $0.kbps == 300 }.map(\.fps), [30, 15, 7, 5])
        XCTAssertNil(rate.step(ewmaMs: 900, unacked: 0, now: now), "nothing left to cut")
    }

    func testRecoveryNeedsThreeSecondsBelow150() {
        var rate = RateAdapt(ceilingKbps: 4000, fps: 30)
        _ = rate.step(ewmaMs: 900, unacked: 0, now: 0)           // 2800
        XCTAssertNil(rate.step(ewmaMs: 100, unacked: 0, now: 0.5))
        XCTAssertNil(rate.step(ewmaMs: 100, unacked: 0, now: 2.0))
        XCTAssertNil(rate.step(ewmaMs: 100, unacked: 0, now: 3.0), "2.5 s clear so far")
        XCTAssertEqual(rate.step(ewmaMs: 100, unacked: 0, now: 3.5), RateAdapt.Target(kbps: 3000, fps: 30), "+5 % of the ceiling")
        XCTAssertEqual(rate.step(ewmaMs: 100, unacked: 0, now: 4.0)?.kbps, 3200)
    }

    func testTheClearTimerRestartsOnAnyStepThatIsNotClear() {
        var rate = RateAdapt(ceilingKbps: 4000, fps: 30)
        _ = rate.step(ewmaMs: 900, unacked: 0, now: 0)
        XCTAssertNil(rate.step(ewmaMs: 100, unacked: 0, now: 0.5))
        XCTAssertNil(rate.step(ewmaMs: 100, unacked: 0, now: 2.5))
        XCTAssertNil(rate.step(ewmaMs: 200, unacked: 0, now: 3.0), "between the thresholds: hold")
        XCTAssertNil(rate.step(ewmaMs: 100, unacked: 0, now: 3.5))
        XCTAssertNil(rate.step(ewmaMs: 100, unacked: 0, now: 6.0))
        XCTAssertNotNil(rate.step(ewmaMs: 100, unacked: 0, now: 6.5))
    }

    func testNoEstimateHolds() {
        var rate = RateAdapt(ceilingKbps: 4000, fps: 30)
        _ = rate.step(ewmaMs: 900, unacked: 0, now: 0)
        for i in 1...20 { XCTAssertNil(rate.step(ewmaMs: nil, unacked: 0, now: Double(i) * 0.5)) }
        XCTAssertEqual(rate.current.kbps, 2800)
    }

    func testFpsIsRestoredBeforeBitrate() {
        var rate = RateAdapt(ceilingKbps: 4000, fps: 30)
        var now = 0.0
        for _ in 0..<20 { _ = rate.step(ewmaMs: 900, unacked: 0, now: now); now += 0.5 }
        XCTAssertEqual(rate.current, RateAdapt.Target(kbps: 300, fps: 5))
        var seen: [RateAdapt.Target] = []
        for _ in 0..<60 {
            if let t = rate.step(ewmaMs: 20, unacked: 0, now: now) { seen.append(t) }
            now += 0.5
        }
        XCTAssertEqual(Array(seen.prefix(4)), [RateAdapt.Target(kbps: 300, fps: 10), RateAdapt.Target(kbps: 300, fps: 20),
                                               RateAdapt.Target(kbps: 300, fps: 30), RateAdapt.Target(kbps: 500, fps: 30)])
        XCTAssertEqual(rate.current, RateAdapt.Target(kbps: 4000, fps: 30), "back at the ceiling, never above")
        XCTAssertNil(rate.step(ewmaMs: 20, unacked: 0, now: now))
    }

    func testLoweringTheCeilingClampsAtOnce() {
        var rate = RateAdapt(ceilingKbps: 8000, fps: 60)
        rate.setCeiling(kbps: 2000, fps: 30)
        XCTAssertEqual(rate.current, RateAdapt.Target(kbps: 2000, fps: 30))
        rate.setCeiling(kbps: 6000, fps: 60)
        XCTAssertEqual(rate.current, RateAdapt.Target(kbps: 2000, fps: 30), "raising the ceiling does not jump; recovery steps do")
        rate.setCeiling(kbps: 10, fps: 1)
        XCTAssertEqual(rate.ceiling, RateAdapt.Target(kbps: 200, fps: 5))
    }

    func testLowConfiguredBitrateStaysBelowTheNormalAdaptationFloor() {
        var rate = RateAdapt(ceilingKbps: 250, fps: 30)
        XCTAssertEqual(rate.current.kbps, 250)
        XCTAssertEqual(rate.step(ewmaMs: 400, unacked: 0, now: 1), .init(kbps: 250, fps: 15))
        rate.setCeiling(kbps: 200, fps: 30)
        XCTAssertEqual(rate.current.kbps, 200)
        XCTAssertEqual(rate.step(ewmaMs: 400, unacked: 0, now: 2), .init(kbps: 200, fps: 7))
    }

    func testDefaultBitrate() {
        // 0.045 bit per pixel per frame, held between 800 and 12000 kbps and under the owner's ceiling.
        XCTAssertEqual(RateAdapt.defaultKbps(width: 1600, height: 1000, fps: 30, maxKbps: 20000), 2160)
        XCTAssertEqual(RateAdapt.defaultKbps(width: 320, height: 200, fps: 30, maxKbps: 20000), 800)
        XCTAssertEqual(RateAdapt.defaultKbps(width: 3840, height: 2160, fps: 60, maxKbps: 20000), 12000)
        XCTAssertEqual(RateAdapt.defaultKbps(width: 3840, height: 2160, fps: 60, maxKbps: 6000), 6000)
        XCTAssertEqual(RateAdapt.defaultKbps(width: 1600, height: 1000, fps: 30, maxKbps: 250), 250)
        XCTAssertEqual(RateAdapt.defaultKbps(width: 1600, height: 1000, fps: 30, maxKbps: 100), 200)
    }
}

final class DirtyRectFilterTests: XCTestCase {
    private let window = CGRect(x: 300, y: 200, width: 400, height: 300)      // points, global
    private let stageOrigin = CGPoint(x: 100, y: 100)

    func testWindowRectInOutputPixelsAtEachScale() {
        // (win.rect - stage.origin) * k, outset 2 px.
        XCTAssertEqual(DirtyRectFilter.windowRectPx(window: window, stageOrigin: stageOrigin, k: 1), CGRect(x: 198, y: 98, width: 404, height: 304))
        XCTAssertEqual(DirtyRectFilter.windowRectPx(window: window, stageOrigin: stageOrigin, k: 1.5), CGRect(x: 298, y: 148, width: 604, height: 454))
        XCTAssertEqual(DirtyRectFilter.windowRectPx(window: window, stageOrigin: stageOrigin, k: 2), CGRect(x: 398, y: 198, width: 804, height: 604))
    }

    func testDirtyRectInsideTheWindowEncodesAtEveryScale() {
        for k in [1.0, 1.5, 2.0] {
            let px = DirtyRectFilter.windowRectPx(window: window, stageOrigin: stageOrigin, k: k)
            // A 10x10 px dirty rect at the window's centre, in output pixels.
            let centre = CGRect(x: (500 - 100) * k - 5, y: (350 - 100) * k - 5, width: 10, height: 10)
            XCTAssertTrue(DirtyRectFilter.shouldEncode(dirtyRects: [centre], windowsPx: [px], forced: false), "k = \(k)")
        }
    }

    func testDirtyRectOutsideEveryTargetWindowIsDroppedAtEveryScale() {
        for k in [1.0, 1.5, 2.0] {
            let px = DirtyRectFilter.windowRectPx(window: window, stageOrigin: stageOrigin, k: k)
            // Another app redrawing under the crop, 20 pt left of the window.
            let outside = CGRect(x: (270 - 100) * k, y: (350 - 100) * k, width: 10 * k, height: 10 * k)
            XCTAssertFalse(DirtyRectFilter.shouldEncode(dirtyRects: [outside], windowsPx: [px], forced: false), "k = \(k)")
            // Using the wrong scale would misjudge it: at k = 2 the same pixel rect computed for
            // k = 1 lies somewhere else entirely.
            let far = CGRect(x: (900 - 100) * k, y: (700 - 100) * k, width: 4, height: 4)
            XCTAssertFalse(DirtyRectFilter.shouldEncode(dirtyRects: [far], windowsPx: [px], forced: false), "k = \(k)")
        }
    }

    func testScaleMatters() {
        // The pixel rect (410...420, 260...270) is inside the window at k = 1 but outside it at k = 2,
        // where the window starts at pixel x = 398 ... and spans y from 198: build one clearly apart.
        let dirty = CGRect(x: 210, y: 110, width: 10, height: 10)
        let at1 = DirtyRectFilter.windowRectPx(window: window, stageOrigin: stageOrigin, k: 1)
        let at2 = DirtyRectFilter.windowRectPx(window: window, stageOrigin: stageOrigin, k: 2)
        XCTAssertTrue(DirtyRectFilter.shouldEncode(dirtyRects: [dirty], windowsPx: [at1], forced: false))
        XCTAssertFalse(DirtyRectFilter.shouldEncode(dirtyRects: [dirty], windowsPx: [at2], forced: false))
    }

    func testTwoPixelOutset() {
        for k in [1.0, 1.5, 2.0] {
            let px = DirtyRectFilter.windowRectPx(window: window, stageOrigin: stageOrigin, k: k)
            let exactLeft = (300 - 100) * k
            // A 1 px column just left of the window edge: within the outset, so it counts
            // (rounding of fractional scales must not lose the window border).
            XCTAssertTrue(DirtyRectFilter.shouldEncode(dirtyRects: [CGRect(x: exactLeft - 1.5, y: 200 * k, width: 1, height: 1)], windowsPx: [px], forced: false))
            // 3 px away: outside.
            XCTAssertFalse(DirtyRectFilter.shouldEncode(dirtyRects: [CGRect(x: exactLeft - 4, y: 200 * k, width: 1, height: 1)], windowsPx: [px], forced: false))
        }
    }

    func testFailOpenAndForced() {
        let px = DirtyRectFilter.windowRectPx(window: window, stageOrigin: stageOrigin, k: 1)
        XCTAssertTrue(DirtyRectFilter.shouldEncode(dirtyRects: nil, windowsPx: [px], forced: false), "missing attachment: encode")
        XCTAssertTrue(DirtyRectFilter.shouldEncode(dirtyRects: [], windowsPx: [px], forced: false), "empty list: encode")
        XCTAssertTrue(DirtyRectFilter.shouldEncode(dirtyRects: [CGRect(x: 0, y: 0, width: 1, height: 1)], windowsPx: [px], forced: true))
        XCTAssertFalse(DirtyRectFilter.shouldEncode(dirtyRects: [CGRect(x: 0, y: 0, width: 1, height: 1)], windowsPx: [], forced: false),
                       "no target window on the stage: another app's redraw")
        XCTAssertFalse(DirtyRectFilter.shouldEncode(dirtyRects: [CGRect(x: 300, y: 200, width: 0, height: 0)], windowsPx: [px], forced: false),
                       "an empty rect is no change")
    }

    func testAnyWindowAnyRect() {
        let a = DirtyRectFilter.windowRectPx(window: CGRect(x: 100, y: 100, width: 100, height: 100), stageOrigin: stageOrigin, k: 2)
        let b = DirtyRectFilter.windowRectPx(window: CGRect(x: 500, y: 100, width: 100, height: 100), stageOrigin: stageOrigin, k: 2)
        let rects = [CGRect(x: 400, y: 400, width: 5, height: 5), CGRect(x: 850, y: 50, width: 5, height: 5)]
        XCTAssertTrue(DirtyRectFilter.shouldEncode(dirtyRects: rects, windowsPx: [a, b], forced: false))
        XCTAssertFalse(DirtyRectFilter.shouldEncode(dirtyRects: [rects[0]], windowsPx: [a, b], forced: false))
    }

    func testLargeDirty() {
        XCTAssertTrue(DirtyRectFilter.isLargeDirty(dirtyRects: [CGRect(x: 0, y: 0, width: 800, height: 600)], outputWidth: 800, outputHeight: 600))
        XCTAssertFalse(DirtyRectFilter.isLargeDirty(dirtyRects: [CGRect(x: 0, y: 0, width: 80, height: 60)], outputWidth: 800, outputHeight: 600))
        XCTAssertTrue(DirtyRectFilter.isLargeDirty(dirtyRects: nil, outputWidth: 800, outputHeight: 600))
        XCTAssertTrue(DirtyRectFilter.isLargeDirty(dirtyRects: [CGRect(x: 0, y: 0, width: 400, height: 600), CGRect(x: 400, y: 0, width: 400, height: 10)],
                                                   outputWidth: 800, outputHeight: 600))
    }
}

final class SettlePlanTests: XCTestCase {
    func testFiveRefreshesAtFiveHertzAfterTheLastRealFrame() {
        var plan = SettlePlan()
        XCTAssertNil(plan.nextDeadline)
        XCTAssertFalse(plan.takeDue(now: 0))
        plan.realFrame(now: 10)
        XCTAssertEqual(plan.nextDeadline ?? 0, 10.2, accuracy: 1e-9)
        XCTAssertFalse(plan.takeDue(now: 10.19), "the slot must stay empty for 200 ms first")
        var times: [Double] = []
        var now = 10.0
        while now < 13 {
            if plan.takeDue(now: now) { times.append(now) }
            now += 0.01
        }
        XCTAssertEqual(times.count, 5)
        for (i, t) in times.enumerated() { XCTAssertEqual(t, 10.2 + Double(i) * 0.2, accuracy: 0.011) }
        XCTAssertNil(plan.nextDeadline)
        XCTAssertEqual(plan.remaining, 0)
    }

    func testARealFrameCancelsTheRemainingRefreshesAndStartsOver() {
        var plan = SettlePlan()
        plan.realFrame(now: 0)
        XCTAssertTrue(plan.takeDue(now: 0.2))
        XCTAssertTrue(plan.takeDue(now: 0.4))
        XCTAssertEqual(plan.remaining, 3)
        plan.realFrame(now: 0.45)
        XCTAssertEqual(plan.remaining, 5)
        XCTAssertFalse(plan.takeDue(now: 0.6), "200 ms of quiet counted from the new frame")
        XCTAssertTrue(plan.takeDue(now: 0.65))
    }

    func testContinuousMotionProducesNoRefresh() {
        var plan = SettlePlan()
        var refreshes = 0
        // A real frame every 33 ms for 3 s.
        for i in 0..<90 {
            let now = Double(i) * 0.033
            if plan.takeDue(now: now) { refreshes += 1 }
            plan.realFrame(now: now)
        }
        XCTAssertEqual(refreshes, 0)
    }

    func testForcedKeyframeIsFollowedByFiveRefreshes() {
        var plan = SettlePlan()
        plan.forcedKeyframe(now: 5)
        var count = 0
        var now = 5.0
        while now < 8 {
            if plan.takeDue(now: now) { count += 1 }
            now += 0.05
        }
        XCTAssertEqual(count, 5)
    }

    func testCancel() {
        var plan = SettlePlan()
        plan.realFrame(now: 0)
        plan.cancel()
        XCTAssertNil(plan.nextDeadline)
        XCTAssertFalse(plan.takeDue(now: 100))
    }

    func testALateTimerDoesNotBurst() {
        var plan = SettlePlan()
        plan.realFrame(now: 0)
        // The pipeline was busy for 3 s: one refresh now, the next 200 ms later, not five at once.
        XCTAssertTrue(plan.takeDue(now: 3))
        XCTAssertFalse(plan.takeDue(now: 3.0001))
        XCTAssertFalse(plan.takeDue(now: 3.19))
        XCTAssertTrue(plan.takeDue(now: 3.2))
    }
}

/// Bytes produced by VideoToolbox on an Apple-silicon Mac (hardware H.264 encoder) for synthetic
/// frames; recorded by the transport research spike.
private enum RealStreams {
    static func data(_ hex: String) -> Data { Data(Hex.decode(hex)!) }

    static let highSPS = data("27640028ac1314601901ffe59a80808083c20109a0")
    static let highPPS = data("28ee3cb0")
    static let highAvcC = data("01640028ffe1001527640028ac1314601901ffe59a80808083c20109a001000428ee3cb0fdf8f800")
    static let highStandardSPS = data("27640028ac56806407ff966a02020204")
    static let highStandardAvcC = data("01640028ffe1001027640028ac56806407ff966a0202020401000428ee3cb0fdf8f800")
    static let mainSPS = data("274d0028898a300c80fff2cd40404041e10084d0")
    static let mainPPS = data("28ee3c80")
    static let mainAvcC = data("014d0028ffe10014274d0028898a300c80fff2cd40404041e10084d001000428ee3c80")
    static let baselineSPS = data("27420028898a300c80fff2cd40404041e10084d0")
    static let constrainedBaselineSPS = data("2742c028ab403203ffcb3501010102")
    static let constrainedBaselineAvcC = data("0142c028ffe1000f2742c028ab403203ffcb350101010201000428ce3c80")
    static let odd1281x721SPS = data("27640020ac13146014417789899a80808083c20109a0")
    static let small322x198SPS = data("27640014ac131424151be2269a80808083c2010898")
    static let uhdSPS = data("27640033ac1314600f0010fa6a0202020f08042680")
    static let wide5kSPS = data("2764003cac52300500043ec05a8080809856bdef8080")
}

final class AVCTests: XCTestCase {
    func testCodecStringFromSPSBytesOneToThree() {
        XCTAssertEqual(AVC.codecString(sps: RealStreams.highSPS), "avc1.640028")
        XCTAssertEqual(AVC.codecString(sps: RealStreams.mainSPS), "avc1.4D0028")
        XCTAssertEqual(AVC.codecString(sps: RealStreams.baselineSPS), "avc1.420028")
        XCTAssertEqual(AVC.codecString(sps: RealStreams.constrainedBaselineSPS), "avc1.42C028")
        XCTAssertEqual(AVC.codecString(sps: RealStreams.odd1281x721SPS), "avc1.640020")
        XCTAssertEqual(AVC.codecString(sps: RealStreams.small322x198SPS), "avc1.640014")
        XCTAssertEqual(AVC.codecString(sps: RealStreams.uhdSPS), "avc1.640033")
        XCTAssertEqual(AVC.codecString(sps: RealStreams.wide5kSPS), "avc1.64003C")
        XCTAssertNil(AVC.codecString(sps: RealStreams.highPPS), "a PPS is not an SPS")
        XCTAssertNil(AVC.codecString(sps: Data([0x27, 0x64])))
        XCTAssertNil(AVC.codecString(sps: Data()))
    }

    func testParseRealAvcC() throws {
        let config = try AVC.parseAvcC(RealStreams.highAvcC)
        XCTAssertEqual(config.profile, 0x64)
        XCTAssertEqual(config.compatibility, 0x00)
        XCTAssertEqual(config.level, 0x28)
        XCTAssertEqual(config.nalLengthSize, 4)
        XCTAssertEqual(config.sps, [RealStreams.highSPS])
        XCTAssertEqual(config.pps, [RealStreams.highPPS])
        XCTAssertEqual(config.codecString, "avc1.640028")

        let main = try AVC.parseAvcC(RealStreams.mainAvcC)
        XCTAssertEqual(main.sps, [RealStreams.mainSPS])
        XCTAssertEqual(main.pps, [RealStreams.mainPPS])
        XCTAssertEqual(main.codecString, "avc1.4D0028")

        let baseline = try AVC.parseAvcC(RealStreams.constrainedBaselineAvcC)
        XCTAssertEqual(baseline.sps, [RealStreams.constrainedBaselineSPS])
        XCTAssertEqual(baseline.codecString, "avc1.42C028")

        let standard = try AVC.parseAvcC(RealStreams.highStandardAvcC)
        XCTAssertEqual(standard.sps, [RealStreams.highStandardSPS])
    }

    func testAvcCCodecStringAgreesWithTheSPS() throws {
        for avcC in [RealStreams.highAvcC, RealStreams.mainAvcC, RealStreams.constrainedBaselineAvcC, RealStreams.highStandardAvcC] {
            let config = try AVC.parseAvcC(avcC)
            XCTAssertEqual(AVC.codecString(sps: config.sps[0]), config.codecString)
        }
    }

    func testMakeAvcCMatchesTheEncoderForNonHighProfiles() {
        // Main and Baseline records have no trailing chroma/bit-depth bytes: byte-identical.
        XCTAssertEqual(AVC.makeAvcC(sps: RealStreams.mainSPS, pps: RealStreams.mainPPS), RealStreams.mainAvcC)
        XCTAssertEqual(AVC.makeAvcC(sps: RealStreams.constrainedBaselineSPS, pps: Data(Hex.decode("28ce3c80")!)), RealStreams.constrainedBaselineAvcC)
    }

    func testMakeAvcCForHighProfileParsesToTheSameConfig() throws {
        let made = try XCTUnwrap(AVC.makeAvcC(sps: RealStreams.highSPS, pps: RealStreams.highPPS))
        // The encoder appends 4 High-profile extension bytes (fd f8 f8 00); the prefix is identical.
        XCTAssertEqual(made, RealStreams.highAvcC.prefix(made.count))
        XCTAssertEqual(RealStreams.highAvcC.count - made.count, 4)
        XCTAssertEqual(try AVC.parseAvcC(made), try AVC.parseAvcC(RealStreams.highAvcC))
    }

    func testMakeAvcCRejectsGarbage() {
        XCTAssertNil(AVC.makeAvcC(sps: RealStreams.highPPS, pps: RealStreams.highPPS))
        XCTAssertNil(AVC.makeAvcC(sps: RealStreams.highSPS, pps: Data()))
        XCTAssertNil(AVC.makeAvcC(sps: Data([0x27]), pps: RealStreams.highPPS))
    }

    func testParseAvcCRejections() {
        func error(_ data: Data) -> AVC.ParseError? {
            do throws(AVC.ParseError) { _ = try AVC.parseAvcC(data); return nil } catch { return error }
        }
        XCTAssertEqual(error(Data()), .truncated)
        XCTAssertEqual(error(Data([1, 2, 3])), .truncated)
        var wrongVersion = RealStreams.highAvcC
        wrongVersion[0] = 2
        XCTAssertEqual(error(wrongVersion), .badVersion)
        var lengthThree = RealStreams.highAvcC
        lengthThree[4] = 0xFE
        XCTAssertEqual(error(lengthThree), .badLengthSize)
        for cut in [8, 20, 27, 29, 31] {
            XCTAssertEqual(error(RealStreams.mainAvcC.prefix(cut)), .truncated, "cut at \(cut)")
        }
        var noSPS = RealStreams.mainAvcC
        noSPS[5] = 0xE0
        XCTAssertNotNil(error(noSPS))
        // An SPS length that points past the end.
        var longSPS = RealStreams.mainAvcC
        longSPS[6] = 0xFF
        XCTAssertEqual(error(longSPS), .truncated)
        // Every truncation is rejected or parsed; none crashes.
        for cut in 0..<RealStreams.highAvcC.count { _ = error(RealStreams.highAvcC.prefix(cut)) }
    }

    func testSPSDimensionsFromRealEncoderOutput() throws {
        // Coded size is a multiple of 16; the visible size comes from the cropping fields.
        let high = try AVC.parseSPS(RealStreams.highSPS)
        XCTAssertEqual(high, AVC.SPSInfo(profile: 100, compatibility: 0, level: 40, width: 1600, height: 1000))
        XCTAssertEqual(try AVC.parseSPS(RealStreams.highStandardSPS).width, 1600)
        XCTAssertEqual(try AVC.parseSPS(RealStreams.highStandardSPS).height, 1000)
        let main = try AVC.parseSPS(RealStreams.mainSPS)
        XCTAssertEqual(main, AVC.SPSInfo(profile: 77, compatibility: 0, level: 40, width: 1600, height: 1000))
        let baseline = try AVC.parseSPS(RealStreams.baselineSPS)
        XCTAssertEqual(baseline, AVC.SPSInfo(profile: 66, compatibility: 0, level: 40, width: 1600, height: 1000))
        let constrained = try AVC.parseSPS(RealStreams.constrainedBaselineSPS)
        XCTAssertEqual(constrained, AVC.SPSInfo(profile: 66, compatibility: 0xC0, level: 40, width: 1600, height: 1000))
        let small = try AVC.parseSPS(RealStreams.small322x198SPS)
        XCTAssertEqual(small, AVC.SPSInfo(profile: 100, compatibility: 0, level: 20, width: 322, height: 198))
        let uhd = try AVC.parseSPS(RealStreams.uhdSPS)
        XCTAssertEqual(uhd, AVC.SPSInfo(profile: 100, compatibility: 0, level: 51, width: 3840, height: 2160))
        let wide = try AVC.parseSPS(RealStreams.wide5kSPS)
        XCTAssertEqual(wide, AVC.SPSInfo(profile: 100, compatibility: 0, level: 60, width: 5120, height: 2160))
    }

    func testOddSessionSizeIsCodedEven() throws {
        // The encoder was created 1281x721. 4:2:0 cropping works in units of 2 px, so the stream
        // itself describes an even picture: the reason the planner only asks for even sizes.
        let odd = try AVC.parseSPS(RealStreams.odd1281x721SPS)
        XCTAssertEqual(odd.width % 2, 0)
        XCTAssertEqual(odd.height % 2, 0)
        XCTAssertLessThanOrEqual(abs(odd.width - 1281), 1)
        XCTAssertLessThanOrEqual(abs(odd.height - 721), 1)
        XCTAssertEqual(odd.level, 32)
    }

    func testParseSPSRejections() {
        func error(_ data: Data) -> AVC.ParseError? {
            do throws(AVC.ParseError) { _ = try AVC.parseSPS(data); return nil } catch { return error }
        }
        XCTAssertEqual(error(Data()), .truncated)
        XCTAssertEqual(error(RealStreams.highPPS), .notSPS)
        XCTAssertEqual(error(RealStreams.highSPS.prefix(6)), .truncated)
        // No truncation or bit flip crashes the parser.
        for cut in 0..<RealStreams.highSPS.count { _ = error(RealStreams.highSPS.prefix(cut)) }
        for index in 1..<RealStreams.uhdSPS.count {
            for bit in 0..<8 {
                var copy = RealStreams.uhdSPS
                copy[index] ^= UInt8(1 << bit)
                _ = error(copy)
            }
        }
        _ = error(Data([0x27] + [UInt8](repeating: 0x00, count: 64)))
        _ = error(Data([0x27] + [UInt8](repeating: 0xFF, count: 64)))
    }

    // MARK: AVCC <-> Annex B

    private func avccSample(_ units: [[UInt8]]) -> Data {
        var out = Data()
        for u in units {
            out.append(contentsOf: [UInt8(u.count >> 24), UInt8((u.count >> 16) & 0xFF), UInt8((u.count >> 8) & 0xFF), UInt8(u.count & 0xFF)])
            out.append(contentsOf: u)
        }
        return out
    }

    func testNalUnits() {
        let idr: [UInt8] = [0x25, 0xB8, 0x00, 0x04, 0x00], sei: [UInt8] = [0x06, 0x05, 0x01, 0x80]
        let sample = avccSample([sei, idr])
        XCTAssertEqual(AVC.nalUnits(avcc: sample), [Data(sei), Data(idr)])
        XCTAssertTrue(AVC.containsIDR(avcc: sample))
        XCTAssertFalse(AVC.containsIDR(avcc: avccSample([[0x21, 0xE0, 0x01]])), "a non-IDR slice (type 1)")
        XCTAssertFalse(AVC.containsIDR(avcc: avccSample([sei])))
        XCTAssertEqual(AVC.nalUnits(avcc: Data()), [])
    }

    func testNalUnitsRejectsBrokenLengths() {
        XCTAssertNil(AVC.nalUnits(avcc: Data([0, 0, 0, 5, 1, 2])), "length past the end")
        XCTAssertNil(AVC.nalUnits(avcc: Data([0, 0, 0])), "truncated length field")
        XCTAssertNil(AVC.nalUnits(avcc: Data([0, 0, 0, 0])), "zero-length NAL unit")
        XCTAssertNil(AVC.nalUnits(avcc: Data([0xFF, 0xFF, 0xFF, 0xFF, 1])))
        XCTAssertNil(AVC.nalUnits(avcc: Data([0, 0, 0, 1, 9]), nalLengthSize: 3))
        XCTAssertFalse(AVC.containsIDR(avcc: Data([0, 0, 0, 5, 0x25])))
        XCTAssertNil(AVC.annexB(avcc: Data([0, 0, 0, 5, 1, 2])))
    }

    func testOtherLengthSizes() {
        XCTAssertEqual(AVC.nalUnits(avcc: Data([0, 2, 0x25, 0x01, 0, 1, 0x06]), nalLengthSize: 2), [Data([0x25, 0x01]), Data([0x06])])
        XCTAssertEqual(AVC.nalUnits(avcc: Data([2, 0x25, 0x01]), nalLengthSize: 1), [Data([0x25, 0x01])])
    }

    func testAnnexBConversion() throws {
        let idr: [UInt8] = [0x25, 0xB8, 0x00, 0x04, 0x00], slice: [UInt8] = [0x21, 0xE0, 0x7F]
        let sample = avccSample([idr, slice])
        XCTAssertEqual(AVC.annexB(avcc: sample), Data([0, 0, 0, 1] + idr + [0, 0, 0, 1] + slice))
        // A keyframe for an Annex B consumer gets the parameter sets in front.
        let config = try AVC.parseAvcC(RealStreams.highAvcC)
        let withConfig = try XCTUnwrap(AVC.annexB(avcc: avccSample([idr]), prepending: config))
        var expected = Data([0, 0, 0, 1]) + RealStreams.highSPS + Data([0, 0, 0, 1]) + RealStreams.highPPS
        expected += Data([0, 0, 0, 1] + idr)
        XCTAssertEqual(withConfig, expected)
    }

    func testAnnexBRoundTrip() {
        let units: [[UInt8]] = [[UInt8](RealStreams.highSPS), [UInt8](RealStreams.highPPS), [0x25, 0xB8, 0x00, 0x04, 0x00, 0x00, 0x03, 0x01, 0xFF], [0x21, 0xE0, 0x7F]]
        let sample = avccSample(units)
        let annexB = AVC.annexB(avcc: sample)!
        XCTAssertEqual(AVC.avcc(annexB: annexB), sample)
        XCTAssertEqual(AVC.nalUnits(avcc: AVC.avcc(annexB: annexB))?.map { [UInt8]($0) }, units)
    }

    func testAnnexBParsingAcceptsThreeByteStartCodes() {
        let a: [UInt8] = [0x27, 0x64, 0x00, 0x28], b: [UInt8] = [0x28, 0xEE], c: [UInt8] = [0x25, 0x88]
        let stream = Data([0, 0, 1] + a + [0, 0, 0, 1] + b + [0, 0, 1] + c)
        XCTAssertEqual(AVC.avcc(annexB: stream), avccSample([a, b, c]))
        XCTAssertEqual(AVC.avcc(annexB: Data()), Data())
        XCTAssertEqual(AVC.avcc(annexB: Data([1, 2, 3, 4])), Data(), "no start code: nothing")
        XCTAssertEqual(AVC.avcc(annexB: Data([0, 0, 0, 1])), Data(), "a start code with nothing after it")
    }
}
