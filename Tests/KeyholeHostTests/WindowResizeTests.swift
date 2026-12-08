import XCTest
import KeyholeCore
@testable import KeyholeHost

final class WindowResizeTests: XCTestCase {
    private func fixture(_ options: [String] = ["--allow-window-resize"]) -> RouterHarness {
        let h = RouterHarness(options)
        let env = h.environment
        let pid = getpid() // only its start time is read; all window operations use fakes
        env.group?.mainPid = pid
        env.group?.pids = [pid]
        var window = RouterHarness.window
        window.pid = pid
        env.live = [window]
        env.geometries[1] = StageGeometry(stage: window.rect, k: 1, windows: [window])
        h.panelGuard.onResize = { target, id, expected, requested in
            guard target == pid, env.live.first?.id == id, env.live[0].rect.size == expected else { return nil }
            env.live[0].rect.size = requested
            return requested
        }
        return h
    }

    private func resize(_ h: RouterHarness, _ request: WindowResizeRequest) -> NoteReason? {
        let result = expectation(description: "resize reply")
        var refusal: NoteReason?
        h.router.resizeWindow(request) { refusal = $0; result.fulfill() }
        wait(for: [result], timeout: 3)
        return refusal
    }

    func testExplicitMatchCapsToTheDisplayAndRestoresOnHandoff() {
        let h = fixture()
        XCTAssertNil(resize(h, .match(g: 1, width: 3840, height: 2160)))
        XCTAssertEqual(h.environment.live[0].rect.size, CGSize(width: 2460, height: 1240))
        XCTAssertEqual(h.router.status.windowMatched, true)
        h.router.flush(.controllerChanged)
        h.router.waitUntilIdle()
        XCTAssertEqual(h.environment.live[0].rect.size, RouterHarness.window.rect.size)
        XCTAssertEqual(h.router.status.windowMatched, false)
    }

    func testDisconnectLeavesOwnerEditsAndClosedWindowsAlone() {
        for removed in [false, true] {
            let h = fixture()
            XCTAssertNil(resize(h, .match(g: 1, width: 800, height: 600)))
            if removed { h.environment.live = [] } else { h.environment.live[0].rect.size.width = 777 }
            h.router.flush(.controllerDisconnected)
            h.router.waitUntilIdle()
            XCTAssertEqual(h.environment.live.first?.rect.size.width, removed ? nil : 777)
            XCTAssertEqual(h.router.status.windowMatched, false)
        }
    }

    func testExplicitRestoreAndLossOfLockOrTrustedTarget() {
        let h = fixture()
        XCTAssertNil(resize(h, .match(g: 1, width: 800, height: 600)))
        XCTAssertNil(resize(h, .restore))
        XCTAssertEqual(h.environment.live[0].rect.size, RouterHarness.window.rect.size)
        h.panelGuard.focus = (.unknown, 7)
        XCTAssertEqual(resize(h, .match(g: 1, width: 800, height: 600)), .blockedWindow)
        h.panelGuard.focus = (.standard, 7)
        XCTAssertEqual(resize(h, .match(g: 2, width: 800, height: 600)), .windowSizeUnavailable)
        XCTAssertNil(resize(h, .match(g: 1, width: 800, height: 600)))
        h.environment.status.session = .locked
        h.router.flush(.hostLocked)
        h.router.waitUntilIdle()
        XCTAssertEqual(h.router.status.windowMatched, false)
        XCTAssertEqual(h.environment.live[0].rect.size, CGSize(width: 800, height: 600))
        XCTAssertEqual(resize(h, .restore), .locked)
        let disabled = fixture([])
        XCTAssertNil(disabled.router.status.windowMatched)
        XCTAssertEqual(resize(disabled, .match(g: 1, width: 800, height: 600)), .windowSizeUnavailable)
    }
}
