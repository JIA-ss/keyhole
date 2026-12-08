import XCTest
import KeyholeCore
@testable import KeyholeHost

final class FrontRestoreObservationTests: XCTestCase {
    private let click = InputEvent.button(g: 1, x: 0.5, y: 0.5, button: 0, down: true, count: 1, mods: [])
    private let wheel = InputEvent.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 3, mods: [])

    private func run(_ events: [InputEvent], onDelivery: @escaping (FakeProbe, RecordingBackend.Call) -> Void,
                     restoreOutcome: Activation.Outcome = .activated(.cooperative),
                     onFirstQuarantine: ((FakeProbe) -> Void)? = nil)
        -> (host: RouterHarness, finalFront: pid_t?, attempts: [pid_t]) {
        let probe = FakeProbe()
        let h = RouterHarness(monitor: SideEffectMonitor(probe: probe, clock: SystemClock()))
        var attempts: [pid_t] = []
        h.router.reactions.restoreObservedFront = { pid, observed in
            guard probe.front == observed else { return .failed }
            attempts.append(pid)
            if case .activated = restoreOutcome { probe.front = pid }
            return restoreOutcome
        }
        h.backend.before = { onDelivery(probe, $0) }
        if let onFirstQuarantine {
            var first = true
            h.router.onScopedNote = { _, _, why in
                if first, why == .backgroundFocusChanged {
                    first = false
                    onFirstQuarantine(probe)
                }
            }
        }
        // Queue both deliveries before the first delayed observation can run.
        h.queue.sync {
            for event in events { XCTAssertNil(h.router.submit(event, from: "controller")) }
        }
        h.router.waitUntilIdle()
        let settled = expectation(description: "both delayed checks ran")
        h.queue.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        return h.queue.sync { (h, probe.front, attempts) }
    }

    private func activateOnClick(_ probe: FakeProbe, _ call: RecordingBackend.Call) {
        if case .press(_, _, _, _, true, _, _) = call { probe.front = 500 }
    }

    func testRestoringAfterClickDoesNotQuarantineOverlappingWheel() {
        let result = run([click, wheel], onDelivery: activateOnClick)
        XCTAssertEqual(result.attempts, [900])
        XCTAssertEqual(result.finalFront, 900)
        XCTAssertEqual(result.host.router.status.backgroundInputOff, ["pointer": .backgroundFocusChanged])
        XCTAssertEqual(result.host.backend.calls.count, 3)
        guard case .press(_, _, _, _, false, _, _) = result.host.backend.calls.last else {
            return XCTFail("quarantining pointer input must release the held button")
        }
    }

    func testRestoringAfterWheelDoesNotQuarantineOverlappingClick() {
        let result = run([wheel, click], onDelivery: { probe, call in
            if case .scroll = call { probe.front = 500 }
        })
        XCTAssertEqual(result.attempts, [900])
        XCTAssertEqual(result.host.router.status.backgroundInputOff, ["wheel": .backgroundFocusChanged])
        XCTAssertEqual(result.finalFront, 900)
        XCTAssertNil(result.host.button(320, 240, down: false))
        XCTAssertNil(result.host.button(320, 240, down: true))
        XCTAssertEqual(result.host.backend.calls.count, 4)
    }

    func testIndependentChangeBeforeConfirmedRestoreStillQuarantinesWheel() {
        let result = run([click, wheel], onDelivery: { probe, call in
            self.activateOnClick(probe, call)
            if case .scroll = call { probe.front = 701 }
        })
        XCTAssertEqual(result.attempts, [900])
        XCTAssertEqual(result.finalFront, 900)
        XCTAssertEqual(result.host.router.status.backgroundInputOff, ["pointer": .backgroundFocusChanged, "wheel": .backgroundFocusChanged])
    }

    func testAnotherActivationOfTargetOrOtherAppAfterRestoreStillQuarantinesWheel() {
        for next: pid_t in [500, 701] {
            let result = run([click, wheel], onDelivery: activateOnClick, onFirstQuarantine: { $0.front = next })
            XCTAssertEqual(result.attempts, [900, 900])
            XCTAssertEqual(result.finalFront, 900)
            XCTAssertEqual(result.host.router.status.backgroundInputOff, ["pointer": .backgroundFocusChanged, "wheel": .backgroundFocusChanged])
        }
    }

    func testUnconfirmedRecoveryCannotExcuseSeparateFrontChange() {
        for outcome: Activation.Outcome in [.failed, .alreadyFront] {
            let result = run([click, wheel], onDelivery: activateOnClick, restoreOutcome: outcome,
                             onFirstQuarantine: { $0.front = 900 })
            XCTAssertEqual(result.attempts, [900, 500])
            XCTAssertEqual(result.host.router.status.backgroundInputOff, ["pointer": .backgroundFocusChanged, "wheel": .backgroundFocusChanged])
        }
    }

    func testLaterLocalUseOrUnknownFrontDoesNotQuarantineOverlappingInput() {
        for localUse in [true, false] {
            let result = run([click, wheel], onDelivery: { probe, call in
                self.activateOnClick(probe, call)
                if case .scroll = call { probe.front = 701 }
            }, onFirstQuarantine: { probe in
                if localUse { probe.idle = 0 } else { probe.front = nil }
            })
            XCTAssertEqual(result.attempts, [900])
            XCTAssertEqual(result.host.router.status.backgroundInputOff, ["pointer": .backgroundFocusChanged])
        }
    }

    func testHandoffDuringActivationCannotQuarantineNewController() {
        let probe = FakeProbe()
        let h = RouterHarness(monitor: SideEffectMonitor(probe: probe, clock: SystemClock()))
        let handoff = expectation(description: "controller changed during activation")
        h.backend.before = { self.activateOnClick(probe, $0) }
        h.router.reactions.restoreObservedFront = { [weak router = h.router] previous, _ in
            router?.flush(.controllerChanged)
            probe.front = previous
            handoff.fulfill()
            return .activated(.cooperative)
        }
        XCTAssertNil(h.button(320, 240, down: true))
        wait(for: [handoff], timeout: 2)
        h.router.waitUntilIdle()
        XCTAssertTrue(h.router.status.backgroundInputOff.isEmpty)
        XCTAssertTrue(h.reasons.isEmpty)
    }
}
