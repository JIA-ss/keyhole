import XCTest
import KeyholeCore
@testable import KeyholeHost

// Regression tests from the security review (committed as reproductions wrapped in
// `XCTExpectFailure`, plain tests since the defects were fixed).
//
// Nothing is posted anywhere: these tests only run the pure key resolution and the key policy.
// The reproductions that need the running server are in e2e/security-review.test.mjs.

final class SecurityReviewKeyPolicyTests: XCTestCase {
    /// Design 9.2 step 3: the hard-deny list cannot be overridden, and it is about the chord that
    /// reaches the Mac. `resolveKey` adds Shift to the event when the Mac layout needs it to type
    /// the character, and the policy used to be asked with the wire modifiers only. With an owner-allowed
    /// `Cmd+#` (acceptable on its own: it is not on the hard-deny list) a client that sends
    /// `{"t":"k","ch":"#","mods":8}` gets Command+Shift+digit-3 posted on a US layout: the
    /// screenshot chord, which is on the non-overridable list as Cmd+Shift+3. The router now hands
    /// the policy the modifiers of the event it is about to post (`eventMods`).
    func testALayoutAddedShiftCannotTurnAnAllowedChordIntoAHardDeniedOne() {
        let layout = LayoutMap(tables: LayoutMap.usTables())
        let allowed = Chord(.command, char: "#")
        XCTAssertTrue(KeyPolicy.isAcceptableExtra(allowed), "Cmd+# itself is a chord the owner may allow")
        let policy = KeyPolicy(options: KeyPolicyOptions(extraChords: [allowed]))

        let resolved = InputRouter.resolveKey(vk: 0, ch: "#", mods: .command, layout: layout)
        XCTAssertEqual(resolved.vk, VK.digit3, "on the US layout # is typed on the 3 key")
        XCTAssertTrue(resolved.flags.contains([.command, .shift]), "the posted event carries Command and Shift")
        XCTAssertTrue(KeyPolicy.isHardDenied(Chord([.command, .shift], char: "3")), "which is the hard-denied screenshot chord")

        let decision = policy.decide(intent: resolved.intent, vk: resolved.vk, focus: .standard, eventMods: resolved.flags.mods)
        XCTAssertEqual(decision, .deny(.policyChord), "an event that is Cmd+Shift+3 on the Mac must be refused")
        // The same chord on a layout that needs no Shift for it stays allowed: only the posted event counts.
        XCTAssertEqual(policy.decide(intent: resolved.intent, vk: resolved.vk, focus: .standard, eventMods: .command),
                       .allow(.menuShortcut))
    }
}

/// Review: the full-access rule was evaluated once at start, with whatever was known then, and a
/// `pid:N` target was only ever checked for "some process has this pid".
final class SecurityReviewTargetTests: XCTestCase {
    /// The rule is applied to the process that is found, on every resolve. The test process itself
    /// is the target here (nothing is launched); `--target-kind chromium` makes it a full-access
    /// target the way an Electron bundle would be.
    func testAProcessThatNeedsTheAcknowledgementIsNotResolvedWithoutIt() {
        let me = "pid:\(getpid())"
        let plain = TargetResolver(target: me)
        XCTAssertEqual(plain.resolve()?.mainPid, getpid())
        XCTAssertNil(plain.refusal)

        let refused = TargetResolver(target: me, kindOverride: .chromium)
        XCTAssertNil(refused.resolve(), "no group: nothing is captured and nothing gets input")
        XCTAssertEqual(refused.refusal?.pid, getpid())
        XCTAssertEqual(refused.refusal?.kind, .chromium)
        XCTAssertNil(refused.resolve(), "and it stays refused")

        let accepted = TargetResolver(target: me, kindOverride: .chromium, fullAccessAcknowledged: true)
        XCTAssertEqual(accepted.resolve()?.kind, .chromium)
        XCTAssertNil(accepted.refusal)
    }

    /// `pid:N` names the process that had the pid when the server started. When that process is
    /// gone, another one that is given the same pid later is not the target.
    func testAReusedPidIsNeverAttached() {
        let pid = getpid()
        let original = ProcessStamp(seconds: 1_000, microseconds: 5)
        let current = Locked<ProcessStamp?>(original)
        let resolver = TargetResolver(target: "pid:\(pid)", stampOf: { _ in current.value })
        XCTAssertEqual(resolver.resolve()?.mainPid, pid)
        XCTAssertTrue(resolver.pidTargetExists)
        // The process ends and the pid is handed to another one, started later.
        current.set(ProcessStamp(seconds: 2_000, microseconds: 0))
        XCTAssertNil(resolver.resolve())
        XCTAssertFalse(resolver.pidTargetExists)
        // Whatever has the pid from now on, even with the old start time, is not attached.
        current.set(original)
        XCTAssertNil(resolver.resolve())

        // A pid that named nothing when the server started never becomes a target.
        let none = TargetResolver(target: "pid:\(pid)", stampOf: { _ in nil })
        XCTAssertFalse(none.pidTargetExists)
        XCTAssertNil(none.resolve())
        XCTAssertNotNil(ProcessStamp.of(pid), "the real start time of a running process can be read")
        XCTAssertEqual(ProcessStamp.of(pid), ProcessStamp.of(pid))
        XCTAssertNil(ProcessStamp.of(999_999))
    }

    /// A target that is not running is looked up on disk by name, so that the rule can refuse it
    /// before it is launched. The applications here are empty bundles made by the test.
    func testAnInstalledApplicationIsFoundByItsNames() throws {
        let root = Fixtures.temporaryDirectory(self)
        func make(_ file: String, info: [String: String], frameworks: [String] = []) throws {
            let contents = root + "/" + file + "/Contents"
            try FileManager.default.createDirectory(atPath: contents + "/Frameworks", withIntermediateDirectories: true)
            for framework in frameworks {
                try FileManager.default.createDirectory(atPath: contents + "/Frameworks/" + framework, withIntermediateDirectories: true)
            }
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: contents + "/Info.plist"))
        }
        try make("Script Runner.app", info: ["CFBundleIdentifier": "com.apple.ScriptEditor2", "CFBundleName": "Script Runner"])
        try make("Chat.app", info: ["CFBundleIdentifier": "com.example.chat", "CFBundleName": "ChatInternal", "CFBundleDisplayName": "Example Chat"],
                 frameworks: ["Electron Framework.framework"])
        try make("Notes.app", info: ["CFBundleIdentifier": "com.example.notes"])

        let byFile = try XCTUnwrap(TargetResolver.installedApplication(named: "script runner", directories: [root]))
        XCTAssertEqual(byFile.bundleId, "com.apple.ScriptEditor2")
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: byFile.bundleId, kind: byFile.kind, acknowledged: false), .needsAcknowledgement)

        let byDisplayName = try XCTUnwrap(TargetResolver.installedApplication(named: "Example Chat", directories: [root]))
        XCTAssertEqual(byDisplayName.bundleId, "com.example.chat")
        XCTAssertEqual(byDisplayName.kind, .chromium, "an Electron bundle is a full-access target before it runs")
        XCTAssertEqual(TargetResolver.installedApplication(named: "chatinternal", directories: [root])?.bundleId, "com.example.chat")

        let harmless = try XCTUnwrap(TargetResolver.installedApplication(named: "Notes", directories: [root]))
        XCTAssertEqual(FullAccessRule.evaluate(bundleId: harmless.bundleId, kind: harmless.kind, acknowledged: false), .allowed)
        XCTAssertNil(TargetResolver.installedApplication(named: "No Such App", directories: [root]))
    }
}

final class SecurityReviewPanelTests: XCTestCase {
    /// Review: the panel-service signal used the time of detection. The service starts before its
    /// window appears and is noticed by a poll up to half a second after the window was recorded,
    /// so the very window the signal exists for was first seen "before" the service and was not held.
    func testAWindowRecordedShortlyBeforeTheServiceWasDetectedIsHeldUnknown() {
        var table = AdmissionTable()
        _ = table.seen(1, now: 5)        // a window that was there long before
        table.record(1, verdict: .standard, now: 5)
        _ = table.seen(2, now: 10)       // the panel window; Accessibility gets it wrong
        table.record(2, verdict: .standard, now: 10.05)
        let detectedAt = 10.4            // the poll sees the service
        XCTAssertEqual(table.verdict(2, panelServiceSince: detectedAt), .standard, "the old rule let it through")
        let since = PanelGuard.panelServiceStart(detectedAt: detectedAt)
        XCTAssertNil(table.verdict(2, panelServiceSince: since), "held unknown while the service runs")
        XCTAssertEqual(table.verdict(1, panelServiceSince: since), .standard, "older windows keep their verdict")
        XCTAssertEqual(table.verdict(2, panelServiceSince: nil), .standard, "and it is released when the service is gone")
    }
}

// MARK: - The LaunchAgent and a server that cannot start

final class ReviewStartFailureTests: XCTestCase {
    /// The LaunchAgent restarts `serve` after every exit code but 0. A start failure (no password,
    /// a mistake in config.json, a busy port) must therefore end with 0 under launchd, or it is a
    /// respawn every ten seconds; on a terminal it keeps its code.
    func testAStartFailureDoesNotAskLaunchdForARestart() {
        XCTAssertEqual(ServeCommand.startFailureExitCode(CLI.exitConfig, underLaunchd: true), 0)
        XCTAssertEqual(ServeCommand.startFailureExitCode(CLI.exitConfig, underLaunchd: false), CLI.exitConfig)
        XCTAssertNotEqual(CLI.exitConfig, 0)
    }
}
