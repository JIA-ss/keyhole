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
            guard target == pid, let index = env.live.firstIndex(where: { $0.id == id && $0.pid == target }),
                  env.live[index].rect == expected else { return nil }
            env.live[index].rect.size = requested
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

    func testFollowUsesOneOriginalReceiptAcrossStaleGeometryAndSeveralSizes() {
        let h = fixture()
        XCTAssertNil(resize(h, .follow(g: 1, width: 640, height: 480, start: true)))
        XCTAssertTrue(h.router.status.windowFollowing, "an already fitting window may follow later changes")
        XCTAssertNil(resize(h, .follow(g: 1, width: 820, height: 620, start: false)))
        XCTAssertEqual(resize(h, .follow(g: 1, width: 910, height: 700, start: false)), .staleGeom)
        let live = h.environment.live[0]
        h.environment.geometries[2] = StageGeometry(stage: live.rect, k: 1, windows: [live])
        XCTAssertNil(resize(h, .follow(g: 2, width: 910, height: 700, start: false)))
        XCTAssertEqual(h.environment.live[0].rect.size, CGSize(width: 910, height: 700))
        h.router.flush(.controllerChanged)
        h.router.waitUntilIdle()
        XCTAssertEqual(h.environment.live[0].rect, RouterHarness.window.rect)
        XCTAssertFalse(h.router.status.windowFollowing)
        XCTAssertEqual(resize(h, .follow(g: 2, width: 920, height: 720, start: false)), .windowSizeUnavailable)
    }

    func testFollowStopsAfterOwnerResizeOrFocusSwitch() {
        let h = fixture()
        XCTAssertNil(resize(h, .follow(g: 1, width: 800, height: 600, start: true)))
        h.environment.live[0].rect.size.width = 770
        let manual = h.environment.live[0]
        h.environment.geometries[2] = StageGeometry(stage: manual.rect, k: 1, windows: [manual])
        XCTAssertEqual(resize(h, .follow(g: 2, width: 900, height: 650, start: false)), .windowSizeUnavailable)
        XCTAssertEqual(h.environment.live[0].rect, manual.rect)
        XCTAssertFalse(h.router.status.windowFollowing)
        XCTAssertNil(resize(h, .follow(g: 2, width: 800, height: 600, start: true)))
        var b = manual
        b.id += 1
        h.environment.live.insert(b, at: 0)
        h.panelGuard.focus = (.standard, b.id)
        XCTAssertEqual(resize(h, .follow(g: 2, width: 920, height: 650, start: false)), .blockedWindow)
        XCTAssertEqual(h.environment.live, [b, manual])
        XCTAssertFalse(h.router.status.windowFollowing)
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

    func testDisconnectRestoresAByIdentityAndKeepsBFocusedAfterItsWindowBecomesMain() {
        let h = fixture()
        let session = HubHarness(["--allow-window-resize"], inputOverride: h.router)
        let connection = session.queue.sync {
            let connection = session.connect()
            session.hub.deliver(FakeSource.jpegFrame(geometry: 1))
            session.hub.received(text: #"{"t":"resize","a":"match","g":1,"w":800,"h":600}"#, from: connection.client)
            return connection
        }
        h.router.waitUntilIdle()
        XCTAssertEqual(h.environment.live[0].rect.size, CGSize(width: 800, height: 600))
        var b = h.environment.live[0]
        b.id += 1
        b.rect = CGRect(x: 50, y: 80, width: 480, height: 320)
        h.environment.live.insert(b, at: 0)
        h.panelGuard.focus = (.standard, b.id)
        session.queue.sync {
            XCTAssertEqual(connection.transport.messages("state").last?["windowMatched"] as? Bool, true)
            session.hub.detached(connection.client, code: 1001)
        }
        h.router.waitUntilIdle()
        XCTAssertEqual(h.environment.live[0].rect, b.rect)
        XCTAssertEqual(h.environment.live[1].rect, RouterHarness.window.rect)
        XCTAssertEqual(h.panelGuard.focus.windowId, b.id)
        XCTAssertEqual(h.router.status.windowMatched, false)
    }

    func testCleanupSkipsAWhenBlockedByASheetEvenAfterFocusMovesToB() {
        let h = fixture()
        XCTAssertNil(resize(h, .match(g: 1, width: 800, height: 600)))
        h.panelGuard.focus = (.standard, 8)
        h.panelGuard.classes[7] = .filePanel // CG still reports standard, AX sees the newly attached sheet
        h.router.flush(.controllerChanged)
        h.router.waitUntilIdle()
        XCTAssertEqual(h.environment.live[0].rect.size, CGSize(width: 800, height: 600))
        XCTAssertEqual(h.panelGuard.focus.windowId, 8)
        XCTAssertEqual(h.router.status.windowMatched, false)
    }

    func testRestoringAfterLocalMoveLeavesTheUsersWindowAlone() {
        let h = fixture()
        XCTAssertNil(resize(h, .match(g: 1, width: 800, height: 600)))
        h.environment.live[0].rect.origin.x += 50
        XCTAssertEqual(resize(h, .restore), .windowSizeUnavailable)
        XCTAssertEqual(h.environment.live[0].rect.size, CGSize(width: 800, height: 600))
        XCTAssertEqual(h.router.status.windowMatched, false)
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
