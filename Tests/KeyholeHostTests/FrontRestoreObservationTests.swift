import XCTest
import KeyholeCore
@testable import KeyholeHost

final class FrontRestoreObservationTests: XCTestCase {
    func testRestoringAfterClickDoesNotQuarantineOverlappingWheel() {
        let probe = FakeProbe()
        let h = RouterHarness(monitor: SideEffectMonitor(probe: probe, clock: SystemClock()))
        var restored: [pid_t] = []
        h.router.reactions.revertFront = { pid in
            restored.append(pid)
            probe.front = pid
        }
        h.backend.before = { call in
            if case .press(_, _, _, _, true, _, _) = call { probe.front = 500 }
        }

        // Drain both jobs together, before the click's first delayed observation.
        h.queue.sync {
            XCTAssertNil(h.router.submit(.button(g: 1, x: 0.5, y: 0.5, button: 0, down: true,
                                                  count: 1, mods: []), from: "controller"))
            XCTAssertNil(h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 3, mods: []), from: "controller"))
        }
        h.router.waitUntilIdle()
        let settled = expectation(description: "both delayed checks ran")
        h.queue.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        h.queue.sync {
            XCTAssertEqual(restored, [900])
            XCTAssertEqual(probe.front, 900)
            XCTAssertEqual(h.router.status.backgroundInputOff, ["pointer": .backgroundFocusChanged])
            XCTAssertEqual(h.backend.calls.count, 3)
            guard case .press(_, _, _, _, false, _, _) = h.backend.calls.last else {
                return XCTFail("quarantining pointer input must release the held button")
            }
        }
    }
}
