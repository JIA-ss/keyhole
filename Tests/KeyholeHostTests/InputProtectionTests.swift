import XCTest
import KeyholeCore
@testable import KeyholeHost

final class InputProtectionTests: XCTestCase {
    func testWindowOrderCannotImpersonateTheFrontProcess() {
        let workspace: pid_t = 901, top: pid_t = 500
        let front = PSN(low: 9), other = PSN(low: 2)
        XCTAssertEqual(LiveSystemProbe.resolveFront(workspace: workspace, front: nil, owners: { [top] }, psn: { _ in other }), workspace)
        XCTAssertEqual(LiveSystemProbe.resolveFront(workspace: workspace, front: front, owners: { [top] }, psn: { _ in nil }), workspace)
        XCTAssertNil(LiveSystemProbe.resolveFront(workspace: workspace, front: front, owners: { [top] }, psn: { _ in other }))
        XCTAssertNil(LiveSystemProbe.resolveFront(workspace: nil, front: nil, owners: { [top] }, psn: { _ in front }))
        XCTAssertEqual(LiveSystemProbe.resolveFront(workspace: workspace, front: front, owners: { [top] },
                                                   psn: { $0 == top ? front : other }), top)
    }

    func testLateObservationAfterHandoffCannotRevertFocusOrDisableTheNextControllersInput() {
        let probe = FakeProbe()
        let h = RouterHarness(monitor: SideEffectMonitor(probe: probe, clock: SystemClock()))
        var reverts: [pid_t] = []
        h.router.reactions.revertFront = { pid, _ in
            reverts.append(pid)
            return .failed
        }
        // Force the whole transition onto the input queue before either delayed check can run.
        h.queue.sync {
            _ = h.router.submit(.wheel(g: 1, x: 0.5, y: 0.5, dx: 0, dy: 1, mods: []), from: "old")
        }
        h.router.waitUntilIdle()
        h.router.flush(.controllerChanged)
        h.router.waitUntilIdle()
        probe.front = 701
        let settled = expectation(description: "delayed input observations completed")
        h.queue.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 1.5)
        XCTAssertTrue(reverts.isEmpty)
        XCTAssertTrue(h.router.status.backgroundInputOff.isEmpty)
        XCTAssertTrue(h.reasons.isEmpty)
    }

    func testHubScopesNotesByEpochAndReportsExistingRestrictionsOnlyToCurrentController() {
        let h = RouterHarness()
        var profile = TargetProfile.defaults(for: .appkit)
        profile.scroll = .off
        h.router.apply(profile: profile)
        h.router.waitUntilIdle()
        let net = HubHarness(inputOverride: h.router)
        let (first, original) = net.queue.sync { net.connect() }
        let (next, later) = net.queue.sync { net.connect(role: "view") }
        let epoch = h.router.inputEpoch
        XCTAssertEqual(original.messages("state").last?["backgroundInputOff"] as? [String: String], ["wheel": "background_profile_off"])
        XCTAssertNil(later.messages("state").last?["backgroundInputOff"])
        net.queue.sync { net.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: next) }
        XCTAssertNotEqual(h.router.inputEpoch, epoch)
        h.router.onScopedNote?(epoch, .pointer, .backgroundFocusChanged)
        net.queue.sync {}
        XCTAssertNil(original.messages("state").last?["backgroundInputOff"])
        XCTAssertEqual(later.messages("state").last?["backgroundInputOff"] as? [String: String], ["wheel": "background_profile_off"])
        XCTAssertFalse(later.messages("note").contains { ($0["why"] as? String) == "background_focus_changed" })
        withExtendedLifetime(first) {}
    }
}
