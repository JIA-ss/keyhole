import XCTest
import KeyholeCore
@testable import KeyholeHost

final class SideEffectObservationTimingTests: XCTestCase {
    private final class Probe: SystemProbe {
        let clock = ManualClock(monotonic: 100)
        var cursor = CGPoint.zero
        var front: pid_t = 1
        var lastLocalInput: TimeInterval = 0
        var duringFrontRead: ((Probe) -> Void)?
        var idleReadDelay: TimeInterval = 0

        func cursorPosition() -> CGPoint? { cursor }
        func frontPid() -> pid_t? {
            let observed = front
            duringFrontRead?(self)
            return observed
        }
        func hidIdleSeconds() -> TimeInterval {
            clock.advance(by: idleReadDelay)
            return clock.monotonic() - lastLocalInput
        }
        func secureInputEnabled() -> Bool { false }
    }

    func testLocalInputWhileReadingBaselineFrontIsCounted() {
        let probe = Probe()
        let monitor = SideEffectMonitor(probe: probe, clock: probe.clock)
        probe.duringFrontRead = { p in
            p.clock.advance(by: 1)
            p.lastLocalInput = p.clock.monotonic()
            p.front = 2
            p.clock.advance(by: 1)
        }
        let before = monitor.sample()
        probe.duringFrontRead = nil
        probe.clock.advance(by: 8)
        XCTAssertEqual(monitor.check(since: before), [])
    }

    func testSlowIdleReadCannotAgeLocalInputOutOfTheObservation() {
        let probe = Probe()
        let monitor = SideEffectMonitor(probe: probe, clock: probe.clock)
        let before = monitor.sample()
        probe.clock.advance(by: 1)
        probe.lastLocalInput = probe.clock.monotonic()
        probe.cursor.x = 10
        probe.clock.advance(by: 9)
        probe.idleReadDelay = 2
        XCTAssertEqual(monitor.check(since: before), [])
    }

    func testIdleMacStillReportsCursorAndFrontChangesDuringSlowReads() {
        let probe = Probe()
        let monitor = SideEffectMonitor(probe: probe, clock: probe.clock)
        probe.duringFrontRead = { $0.clock.advance(by: 2) }
        probe.idleReadDelay = 2
        let before = monitor.sample()
        probe.clock.advance(by: 8)
        probe.cursor.x = 10
        probe.front = 2
        XCTAssertEqual(monitor.check(since: before), [
            .cursorMoved(from: .zero, to: CGPoint(x: 10, y: 0)),
            .frontChanged(from: 1, to: 2),
        ])
    }
}
