import XCTest
import KeyholeCore
@testable import KeyholeHost

// Reproductions from the security review. As in InputReviewTests.swift, each test states behaviour
// the design asks for and the code does not have yet, and its assertion is wrapped in
// `XCTExpectFailure` so the suite stays green while the defect exists. When the defect is fixed the
// test reports "expected failure did not occur": remove the `XCTExpectFailure` line then and keep
// the test as the regression test.
//
// Nothing is posted anywhere: these tests only run the pure key resolution and the key policy.
// The reproductions that need the running server are in e2e/security-review.test.mjs.

final class SecurityReviewKeyPolicyTests: XCTestCase {
    /// Design 9.2 step 3: the hard-deny list cannot be overridden, and it is about the chord that
    /// reaches the Mac. `resolveKey` adds Shift to the event when the Mac layout needs it to type
    /// the character, but the policy is asked with the wire modifiers only. With an owner-allowed
    /// `Cmd+#` (acceptable on its own: it is not on the hard-deny list) a client that sends
    /// `{"t":"k","ch":"#","mods":8}` gets Command+Shift+digit-3 posted on a US layout: the
    /// screenshot chord, which is on the non-overridable list as Cmd+Shift+3.
    func testALayoutAddedShiftCannotTurnAnAllowedChordIntoAHardDeniedOne() {
        let layout = LayoutMap(tables: LayoutMap.usTables())
        let allowed = Chord(.command, char: "#")
        XCTAssertTrue(KeyPolicy.isAcceptableExtra(allowed), "Cmd+# itself is a chord the owner may allow")
        let policy = KeyPolicy(options: KeyPolicyOptions(extraChords: [allowed]))

        let resolved = InputRouter.resolveKey(vk: 0, ch: "#", mods: .command, layout: layout)
        XCTAssertEqual(resolved.vk, VK.digit3, "on the US layout # is typed on the 3 key")
        XCTAssertTrue(resolved.flags.contains([.command, .shift]), "the posted event carries Command and Shift")
        XCTAssertTrue(KeyPolicy.isHardDenied(Chord([.command, .shift], char: "3")), "which is the hard-denied screenshot chord")

        let decision = policy.decide(intent: resolved.intent, vk: resolved.vk, focus: .standard)
        XCTExpectFailure("the hard-deny check uses the wire modifiers, not the modifiers of the event that is posted")
        XCTAssertEqual(decision, .deny(.policyChord), "an event that is Cmd+Shift+3 on the Mac must be refused")
    }
}
