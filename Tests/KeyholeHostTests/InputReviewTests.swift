import XCTest
import CoreGraphics
import KeyholeCore
@testable import KeyholeHost

// Reproductions from the input-correctness review. Every test here states behaviour the design
// asks for and that the code does not have yet, so each assertion block is wrapped in
// `XCTExpectFailure`: the suite stays green while the defect exists. When a defect is fixed its
// test reports "expected failure did not occur"; remove the `XCTExpectFailure` line of that test
// then and keep the test as the regression test.
//
// Nothing is posted to any application: the router runs over `RecordingBackend`, the backend over
// `RecordingPoster`.

private extension RecordingBackend.Call {
    var isButtonUp: Bool {
        if case .press(_, _, _, _, false, _, _) = self { return true }
        return false
    }

    func isKeyUp(_ vk: UInt16) -> Bool {
        if case .key(let code, false, _, _, _, _) = self { return code == vk }
        return false
    }
}

/// A guard whose focus verdict can change the world in the middle of a key job.
private final class HookGuard: PanelGuarding {
    var isAvailable = true
    var onFocus: (() -> Void)?

    func classifyNow(windowId: UInt32, pid: pid_t) -> WindowClass { .standard }
    func focusVerdict(pid: pid_t) -> (cls: WindowClass, windowId: UInt32?) {
        let hook = onFocus
        onFocus = nil
        hook?()
        return (.standard, 7)
    }
    func unminimize(pid: pid_t) {}
}

final class InputReviewReleaseTests: XCTestCase {
    private static let off = TargetProfile(click: .off, scroll: .off, key: .off, text: .off, drag: .off, recipe: .appkit)

    /// Design 9.1: "an accepted down always gets its up". When a kind of action is switched off
    /// (profile, or the side-effect monitor after a front-process change) the up of a down that was
    /// already delivered must still go out, otherwise the target is left inside its mouse-tracking
    /// loop with the button down.
    func testAButtonUpIsDeliveredAfterPointerInputWasSwitchedOff() {
        let h = RouterHarness()
        h.button(50, 60, down: true)
        XCTAssertEqual(h.backend.calls.count, 1)
        h.router.apply(profile: InputReviewReleaseTests.off)
        h.router.waitUntilIdle()
        h.button(50, 60, down: false)
        XCTExpectFailure("the up of a delivered down is refused once the kind is in disabledKinds")
        XCTAssertTrue(h.backend.calls.contains(where: \.isButtonUp), "calls: \(h.backend.calls)")
    }

    /// The same for the release path: a flush after the downgrade must still post the ups.
    func testAFlushReleasesHeldStateAfterTheKindWasSwitchedOff() {
        let h = RouterHarness()
        h.key(0, down: true, ch: "a")
        h.button(50, 60, down: true)
        XCTAssertEqual(h.backend.calls.count, 2)
        h.router.apply(profile: InputReviewReleaseTests.off)
        h.router.waitUntilIdle()
        h.router.flush(.controllerDisconnected)
        h.router.waitUntilIdle()
        XCTExpectFailure("releaseAll goes through deliver(), which refuses switched-off kinds")
        XCTAssertTrue(h.backend.calls.contains(where: \.isButtonUp), "calls: \(h.backend.calls)")
        XCTAssertTrue(h.backend.calls.contains { $0.isKeyUp(0) }, "calls: \(h.backend.calls)")
    }

    /// A key that dismisses the target's only window: the down is delivered, the window goes away,
    /// the up arrives while `target != visible`. The up must still reach the process.
    func testAKeyUpIsDeliveredWhenTheTargetStoppedBeingVisible() {
        let h = RouterHarness()
        h.key(VK.return, down: true)
        XCTAssertEqual(h.backend.calls.count, 1)
        h.environment.status = SourceStatus(target: .noWindow, session: .ok, capturePermitted: true, capture: .running)
        h.key(VK.return, down: false)
        XCTExpectFailure("gate A at arrival refuses ups too, and nothing releases the held key")
        XCTAssertTrue(h.backend.calls.contains { $0.isKeyUp(VK.return) }, "calls: \(h.backend.calls)")
    }

    /// The user holds Right, adds Control and lets go of Right: the up arrives with modifiers that
    /// policy denies for a down (Ctrl+arrows). Policy is about what a down may trigger; the up of an
    /// accepted down must not be judged again.
    func testAKeyUpIsNotJudgedByChordPolicy() {
        let h = RouterHarness()
        h.key(VK.right, down: true)
        XCTAssertEqual(h.backend.calls.count, 1)
        let refusal = h.key(VK.right, down: false, mods: [.control])
        XCTExpectFailure("submit() runs KeyPolicy on ups with the modifiers of the up")
        XCTAssertNil(refusal)
        XCTAssertTrue(h.backend.calls.contains { $0.isKeyUp(VK.right) }, "calls: \(h.backend.calls)")
    }

    /// A button up that waited longer than the job lifetime behind slow work (a long text job, an
    /// Accessibility timeout) is dropped as stale while the grab stays active.
    func testAButtonUpOlderThanTheJobLifetimeIsStillDelivered() {
        let h = RouterHarness()
        h.button(50, 60, down: true)
        XCTAssertEqual(h.backend.calls.count, 1)
        h.queue.suspend()
        _ = h.router.submit(.button(g: 1, x: 50.0 / 640, y: 60.0 / 480, button: 0, down: false, count: 1, mods: []), from: "t")
        h.clock.advance(by: WireLimits.inputJobTTL + 0.5)
        h.queue.resume()
        h.router.waitUntilIdle()
        XCTExpectFailure("the stale-job rule drops ups as well; the button stays down in the target")
        XCTAssertTrue(h.backend.calls.contains(where: \.isButtonUp), "calls: \(h.backend.calls)")
    }

    /// An auto-repeat of a held key loses gate A between the focus verdict and the post (a flush
    /// arrived meanwhile). The held key must still be released by that flush.
    func testARepeatThatLosesTheGateDoesNotForgetTheHeldKey() {
        let environment = FakeEnvironment()
        environment.live = [RouterHarness.window]
        environment.geometries[1] = StageGeometry(stage: RouterHarness.window.rect, k: 2, windows: [RouterHarness.window])
        let panelGuard = HookGuard()
        let backend = RecordingBackend()
        let queue = DispatchQueue(label: "dev.keyhole.test.input.review")
        let router = InputRouter(options: InputRouter.Options(config: Fixtures.config()), environment: environment,
                                 panelGuard: panelGuard, background: backend, layout: LayoutMap(tables: LayoutMap.usTables()),
                                 permissions: { true }, clock: ManualClock(), queue: queue)
        _ = router.submit(.key(vk: 0, down: true, mods: [], isRepeat: false, ch: "a"), from: "t")
        router.waitUntilIdle()
        XCTAssertEqual(backend.calls.count, 1)
        // The controller disconnects while the repeat is inside its Accessibility round trip.
        panelGuard.onFocus = { [unowned router] in router.flush(.controllerDisconnected) }
        _ = router.submit(.key(vk: 0, down: true, mods: [], isRepeat: true, ch: "a"), from: "t")
        router.waitUntilIdle()
        router.waitUntilIdle()
        XCTExpectFailure("key() calls keys.up(vk) for a repeat that failed gate A, so releaseAll finds nothing held")
        XCTAssertTrue(backend.calls.contains { $0.isKeyUp(0) }, "calls: \(backend.calls)")
    }
}

final class InputReviewBackendTests: XCTestCase {
    private func make() -> (BackgroundBackend, RecordingPoster) {
        let poster = RecordingPoster()
        let clock = ManualClock()
        let sleeper: Sleeper = { clock.advance(by: $0) }
        let session = FocusSession(poster: poster, clock: clock, enabled: true, sleeper: sleeper)
        let backend = BackgroundBackend(poster: poster, factory: EventFactory(skylight: nil), focus: session, clock: clock, sleeper: sleeper)
        return (backend, poster)
    }

    /// Text chunks are keyboard events of the `typed` route. The reference (cua `keyboard.rs`,
    /// `prepare_keyboard_event`, used by `type_text_while`) attaches the authentication message to
    /// every text key event; without it Chromium-class targets do not accept the keystrokes.
    func testTextChunksAskForTheEnvelopeLikeTypedKeys() throws {
        let (backend, poster) = make()
        try backend.text(chunk: Array("hi".utf16), route: KeyRoute(pid: 500, windowId: 7, kind: .typed))
        let auth = poster.entries.compactMap { entry -> Bool? in
            if case .pid(_, let auth) = entry { return auth }
            return nil
        }
        XCTExpectFailure("BackgroundBackend.text posts with auth: false")
        XCTAssertEqual(auth, [true, true])
    }

    /// The reference (cua `keyboard.rs`, `pid_key_press`) posts the key-up of a pid-routed Command
    /// chord without Command: a Mac Catalyst app that is not frontmost drops a pid-routed key-up
    /// that carries Command and then repeats its key command.
    func testAPidRoutedKeyUpDoesNotCarryCommand() throws {
        let (backend, poster) = make()
        let route = KeyRoute(pid: 500, windowId: 7, kind: .menuShortcut)
        try backend.key(vk: VK.z, down: true, flags: [.maskCommand], route: route, repeat: false)
        try backend.key(vk: VK.z, down: false, flags: [.maskCommand], route: route, repeat: false)
        let up = try XCTUnwrap(poster.events.last)
        XCTAssertEqual(up.kind, .keyUp)
        XCTExpectFailure("the up is posted with the flags of the down, Command included")
        XCTAssertEqual(up.flags & CGEventFlags.maskCommand.rawValue, 0)
    }
}
