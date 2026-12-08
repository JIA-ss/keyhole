import XCTest
import CoreGraphics
import KeyholeCore
@testable import KeyholeHost

/// The control protocol as the Hub speaks it (design 5.2, 5.3, 7.3, 10.4), with a recording transport
/// in place of a socket.
final class HubTests: XCTestCase {
    func testAttentionIsPayloadFreeForLiveClientsEvenWhenVideoIsPaused() {
        let h = HubHarness(["--notify-badges"])
        let (paused, a) = h.connect()
        let (_, pending) = h.connect(hello: false)
        h.hub.received(text: #"{"t":"set","paused":true}"#, from: paused)
        let sample = h.clock.monotonic()
        h.clock.advance(by: 1)
        let (_, newer) = h.connect()
        h.hub.notifyAttention(observedAt: sample)
        XCTAssertEqual(a.messages("attention").first?.count, 1)
        XCTAssertTrue(newer.messages("attention").isEmpty)
        XCTAssertTrue(pending.messages("attention").isEmpty)
        h.source.currentStatus.session = .locked
        h.hub.notifyAttention(observedAt: h.clock.monotonic())
        XCTAssertEqual(a.messages("attention").count, 1)
        h.source.currentStatus.session = .offConsole
        h.hub.notifyAttention(observedAt: h.clock.monotonic())
        XCTAssertEqual(a.messages("attention").count, 1)
        h.source.currentStatus.session = .ok
        h.source.currentStatus.capturePermitted = false
        h.hub.notifyAttention(observedAt: h.clock.monotonic())
        XCTAssertEqual(a.messages("attention").count, 1)
        h.source.currentStatus.capturePermitted = true
        h.clock.advance(by: WireLimits.sessionIdleTimeout / 2)
        h.hub.notifyAttention(observedAt: h.clock.monotonic())
        XCTAssertEqual(a.messages("attention").count, 2)
        h.clock.advance(by: WireLimits.sessionIdleTimeout / 2 + 1)
        h.hub.notifyAttention(observedAt: h.clock.monotonic())
        XCTAssertEqual(a.messages("attention").count, 2, "attention must not extend the idle timeout")
    }

    func testAttentionIsOptIn() {
        let h = HubHarness()
        let (_, client) = h.connect()
        h.hub.notifyAttention(observedAt: h.clock.monotonic())
        XCTAssertTrue(client.messages("attention").isEmpty)
    }

    // MARK: hello

    func testHelloIsAnsweredWithHelloThenState() {
        let h = HubHarness()
        let (_, t) = h.connect()
        XCTAssertEqual(Array(t.types.prefix(2)), ["hello", "state"])
        let hello = t.messages("hello")[0]
        XCTAssertEqual(hello["v"] as? Int, 1)
        XCTAssertEqual(hello["role"] as? String, "control")
        XCTAssertEqual(hello["conn"] as? String, "loopback")
        XCTAssertEqual((hello["target"] as? [String: Any])?["bundle"] as? String, "dev.keyhole.fixture")
        XCTAssertEqual((hello["caps"] as? [String: Any])?["input"] as? Bool, true)
        let state = t.messages("state")[0]
        XCTAssertEqual(state["controller"] as? Bool, true)
        XCTAssertEqual(state["input"] as? String, "on")
        XCTAssertEqual(state["viewers"] as? Int, 0)
        XCTAssertNil(t.closed)
        XCTAssertEqual(h.source.keyframeRequests, [.jpeg])
        XCTAssertEqual(h.source.demands.last?.jpegClients, 1)
        XCTAssertTrue(h.auditEvents.contains("ws_open"))
    }

    func testAnotherProtocolVersionIsClosedWith4004() {
        let h = HubHarness()
        let (client, t) = h.connect(hello: false)
        h.hub.received(text: #"{"t":"hello","v":2,"codec":"jpeg","role":"view","dpr":1,"vw":10,"vh":10}"#, from: client)
        XCTAssertEqual(t.closed?.code, WSCloseCode.versionUnsupported)
        XCTAssertTrue(t.texts.isEmpty)
        XCTAssertEqual(h.hub.clientCount, 0)
    }

    func testAnythingBeforeHelloIsClosedWith1008() {
        let h = HubHarness()
        let (client, t) = h.connect(hello: false)
        h.hub.received(text: #"{"t":"ping","c":1}"#, from: client)
        XCTAssertEqual(t.closed?.code, WSCloseCode.policyViolation)

        let (other, t2) = h.connect(hello: false)
        h.hub.received(text: "not json", from: other)
        XCTAssertEqual(t2.closed?.code, WSCloseCode.policyViolation)
    }

    func testMissingHelloIsClosedAfterTheDeadline() {
        let h = HubHarness()
        let (_, t) = h.connect(hello: false)
        h.clock.advance(by: WireLimits.helloDeadline - 0.5)
        h.hub.tick(now: h.clock.monotonic())
        XCTAssertNil(t.closed)
        h.clock.advance(by: 1)
        h.hub.tick(now: h.clock.monotonic())
        XCTAssertEqual(t.closed?.code, WSCloseCode.policyViolation)
    }

    func testH264RequestIsServedTheCodecTheSourceHas() {
        let h = HubHarness()
        let (client, t) = h.connect(codec: "h264")
        XCTAssertEqual(client.codec, .jpeg)
        h.hub.deliver(FakeSource.jpegFrame())
        XCTAssertEqual((t.messages("config").first?["codec"] as? String), "jpeg")
        XCTAssertEqual(t.binaries.count, 1)
    }

    // MARK: ping, errors

    func testPingIsAnsweredWithPongEchoingTheClientTime() {
        let h = HubHarness()
        let (client, t) = h.connect()
        h.hub.received(text: #"{"t":"ping","c":4242.5}"#, from: client)
        let pong = t.messages("pong")
        XCTAssertEqual(pong.count, 1)
        XCTAssertEqual(pong[0]["c"] as? Double, 4242.5)
        XCTAssertEqual(pong[0]["s"] as? Double, h.clock.monotonicMs())
    }

    func testUnknownTypeIsAnErrWithoutClosing() {
        let h = HubHarness()
        let (client, t) = h.connect()
        for _ in 0..<5 { h.hub.received(text: #"{"t":"nope"}"#, from: client) }
        XCTAssertEqual(t.messages("err").count, 5)
        XCTAssertEqual(t.messages("err")[0]["code"] as? String, "unknown_type")
        XCTAssertNil(t.closed)
    }

    func testThreeBadMessagesInTenSecondsClose1008() {
        let h = HubHarness()
        let (client, t) = h.connect()
        h.hub.received(text: "{", from: client)
        h.hub.received(text: #"{"t":"ack"}"#, from: client)
        XCTAssertNil(t.closed)
        XCTAssertEqual(t.messages("err").count, 2)
        h.hub.received(text: #"{"t":"m","g":1,"x":7,"y":0}"#, from: client)
        XCTAssertEqual(t.closed?.code, WSCloseCode.policyViolation)
    }

    func testBadMessagesSpreadOverTimeDoNotClose() {
        let h = HubHarness()
        let (client, t) = h.connect()
        for _ in 0..<4 {
            h.hub.received(text: "{", from: client)
            h.clock.advance(by: WireLimits.badMessageWindow + 1)
        }
        XCTAssertNil(t.closed)
    }

    func testASecondHelloIsABadMessage() {
        let h = HubHarness()
        let (client, t) = h.connect()
        h.hub.received(text: #"{"t":"hello","v":1,"codec":"jpeg","role":"view","dpr":1,"vw":10,"vh":10}"#, from: client)
        XCTAssertEqual(t.messages("err").count, 1)
        XCTAssertEqual(t.messages("hello").count, 1)
    }

    // MARK: Video

    func testConfigAndGeomPrecedeTheFirstFrameAndSeqStartsAtOne() {
        let h = HubHarness()
        let (_, t) = h.connect()
        h.hub.deliver(FakeSource.jpegFrame(payload: [0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9]))

        XCTAssertEqual(t.types, ["hello", "state", "config", "geom"])
        let config = t.messages("config")[0]
        XCTAssertEqual(config["epoch"] as? Int, 1)
        XCTAssertEqual(config["codec"] as? String, "jpeg")
        XCTAssertEqual(config["w"] as? Int, 640)
        XCTAssertEqual(config["h"] as? Int, 400)
        let geom = t.messages("geom")[0]
        XCTAssertEqual(geom["g"] as? Int, 1)
        XCTAssertEqual(geom["w"] as? Double, 640)
        XCTAssertEqual(geom["h"] as? Double, 400)
        XCTAssertEqual(geom["ox"] as? Double, 0)

        XCTAssertEqual(t.binaries.count, 1)
        let message = [UInt8](t.binaries[0])
        XCTAssertEqual(message.count, 20 + 7)
        XCTAssertEqual(message[0], 2, "type 2 is JPEG")
        XCTAssertEqual(message[1] & 1, 1, "key flag")
        XCTAssertEqual(UInt16(message[2]) | UInt16(message[3]) << 8, 1, "epoch")
        XCTAssertEqual(UInt32(message[4]) | UInt32(message[5]) << 8 | UInt32(message[6]) << 16 | UInt32(message[7]) << 24, 1, "seq")
        XCTAssertEqual(Array(message[20...]), [0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9])
    }

    func testJPEGIsHeldAtTwoUnackedFramesAndResumesOnAck() {
        let h = HubHarness()
        let (client, t) = h.connect()
        for _ in 0..<5 { h.hub.deliver(FakeSource.jpegFrame()) }
        XCTAssertEqual(t.binaries.count, WireLimits.jpegAckWindow)
        XCTAssertEqual(client.framesSkipped, 3)

        h.hub.received(text: #"{"t":"ack","seq":2}"#, from: client)
        for _ in 0..<5 { h.hub.deliver(FakeSource.jpegFrame()) }
        XCTAssertEqual(t.binaries.count, 4)
        // config and geom are sent once per format and geometry.
        XCTAssertEqual(t.messages("config").count, 1)
        XCTAssertEqual(t.messages("geom").count, 1)
    }

    func testAckOfAFrameThatWasNeverSentIsABadMessage() {
        let h = HubHarness()
        let (client, t) = h.connect()
        h.hub.deliver(FakeSource.jpegFrame())
        h.hub.received(text: #"{"t":"ack","seq":9}"#, from: client)
        XCTAssertEqual(t.messages("err").count, 1)
        XCTAssertNil(t.closed)
    }

    func testANewGeometryIsAnnouncedRelativeToTheFirstStageOrigin() {
        let h = HubHarness()
        let (client, t) = h.connect()
        h.hub.deliver(FakeSource.jpegFrame(geometry: 1, origin: CGPoint(x: 100, y: 50)))
        h.hub.received(text: #"{"t":"ack","seq":1}"#, from: client)
        h.hub.deliver(FakeSource.jpegFrame(geometry: 2, origin: CGPoint(x: 130, y: 40)))
        let geoms = t.messages("geom")
        XCTAssertEqual(geoms.count, 2)
        XCTAssertEqual(geoms[0]["ox"] as? Double, 0)
        XCTAssertEqual(geoms[1]["g"] as? Int, 2)
        XCTAssertEqual(geoms[1]["ox"] as? Double, 30)
        XCTAssertEqual(geoms[1]["oy"] as? Double, -10)
    }

    func testAFormatChangeStartsANewEpoch() {
        let h = HubHarness()
        let (client, t) = h.connect()
        h.hub.deliver(FakeSource.jpegFrame())
        h.hub.received(text: #"{"t":"ack","seq":1}"#, from: client)
        h.hub.deliver(FakeSource.jpegFrame(width: 320, height: 200))
        XCTAssertEqual(t.messages("config").map { $0["epoch"] as? Int }, [1, 2])
        XCTAssertEqual(t.messages("config")[1]["w"] as? Int, 320)
    }

    func testAPausedClientGetsNoFramesAndAKeyframeOnResume() {
        let h = HubHarness()
        let (client, t) = h.connect()
        h.hub.received(text: #"{"t":"set","paused":true}"#, from: client)
        XCTAssertEqual(h.source.demands.last?.jpegClients, 0)
        XCTAssertEqual(h.source.demands.last?.isIdle, true)
        h.hub.deliver(FakeSource.jpegFrame())
        XCTAssertTrue(t.binaries.isEmpty)

        let before = h.source.keyframeRequests.count
        h.hub.received(text: #"{"t":"set","paused":false}"#, from: client)
        XCTAssertEqual(h.source.demands.last?.jpegClients, 1)
        XCTAssertEqual(h.source.keyframeRequests.count, before + 1)
        h.hub.deliver(FakeSource.jpegFrame())
        XCTAssertEqual(t.binaries.count, 1)
    }

    func testEveryClientHasItsOwnSeq() {
        let h = HubHarness()
        let (_, first) = h.connect()
        h.hub.deliver(FakeSource.jpegFrame())
        let (_, second) = h.connect(role: "view")
        h.hub.deliver(FakeSource.jpegFrame())
        func seq(_ data: Data) -> UInt8 { [UInt8](data)[4] }
        XCTAssertEqual(first.binaries.map(seq), [1, 2])
        XCTAssertEqual(second.binaries.map(seq), [1])
        XCTAssertEqual(second.messages("config").count, 1)
    }

    // MARK: Control and input

    func testTheFirstControlClientControlsAndOthersWatch() {
        let h = HubHarness()
        let (a, ta) = h.connect()
        let (b, tb) = h.connect()
        XCTAssertEqual(ta.messages("hello")[0]["role"] as? String, "control")
        XCTAssertEqual(tb.messages("hello")[0]["role"] as? String, "view")
        XCTAssertEqual(tb.messages("state").last?["controller"] as? Bool, false)
        XCTAssertEqual(ta.messages("state").last?["viewers"] as? Int, 1)

        h.hub.received(text: #"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: b)
        XCTAssertEqual(tb.messages("note").first?["why"] as? String, "not_controller")
        h.hub.received(text: #"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: a)
        XCTAssertEqual(h.sink?.entries.count, 1)
        XCTAssertTrue(ta.messages("note").isEmpty)
    }

    func testTakeControlMovesControlAndTellsThePreviousController() {
        let h = HubHarness()
        let (_, ta) = h.connect()
        let (b, tb) = h.connect()
        h.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: b)
        XCTAssertEqual(tb.messages("state").last?["controller"] as? Bool, true)
        XCTAssertEqual(ta.messages("state").last?["controller"] as? Bool, false)
        let note = ta.messages("note").first
        XCTAssertEqual(note?["why"] as? String, "control_taken")
        XCTAssertEqual(note?["by"] as? String, b.session.logId)
        XCTAssertTrue(h.auditEvents.contains("control_taken"))
        // The held keys of the previous controller are released.
        XCTAssertEqual(h.sink?.entries.last?.serialized().contains("controller_changed"), true)
    }

    func testTakeControlIsLimitedPerSession() {
        let h = HubHarness()
        let (a, _) = h.connect()
        let (b, tb) = h.connect()
        h.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: b)
        h.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: a)
        h.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: b)
        XCTAssertEqual(tb.messages("note").last?["why"] as? String, "rate")
        XCTAssertEqual(tb.messages("state").last?["controller"] as? Bool, false)
    }

    func testControlIsFreedWhenTheControllerLeaves() {
        let h = HubHarness()
        let (a, _) = h.connect()
        let (b, tb) = h.connect()
        h.hub.detached(a, code: 1001)
        XCTAssertEqual(h.hub.clientCount, 1)
        XCTAssertEqual(tb.messages("state").last?["viewers"] as? Int, 1)
        h.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: b)
        XCTAssertEqual(tb.messages("state").last?["controller"] as? Bool, true)
    }

    // MARK: Reconnect (review: a page that comes back after a silent path loss)

    func testAPageThatReconnectsWhileItsDeadSocketStillControlsGetsControlBack() {
        let h = HubHarness()
        let session = h.session()
        let (a, ta) = h.connect(session: session)
        let (_, tc) = h.connect()   // somebody else, watching
        h.hub.received(text: #"{"t":"b","g":1,"x":0.5,"y":0.5,"btn":0,"down":true}"#, from: a)
        // The path dies without a close. The page gives up after 20 s and opens a new socket; the
        // server keeps the old one for 45 s.
        h.clock.advance(by: 25)
        h.hub.tick(now: h.clock.monotonic())
        let (b, tb) = h.connect(session: session)
        XCTAssertEqual(tb.messages("hello")[0]["role"] as? String, "control")
        XCTAssertEqual(tb.messages("state").last?["controller"] as? Bool, true)
        XCTAssertEqual(ta.messages("state").last?["controller"] as? Bool, false)
        XCTAssertEqual(tc.messages("state").last?["controller"] as? Bool, false)
        XCTAssertEqual(h.sink?.entries.last?.serialized().contains("controller_changed"), true, "held input of the old socket is released")
        h.hub.received(text: #"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: b)
        XCTAssertTrue(tb.messages("note").isEmpty)
        // The dead socket going away later changes nothing.
        h.hub.detached(a, code: 1001)
        XCTAssertEqual(tb.messages("state").last?["controller"] as? Bool, true)
    }

    func testAnotherSessionDoesNotGetControlFromASilentController() {
        let h = HubHarness()
        _ = h.connect()
        h.clock.advance(by: 25)
        h.hub.tick(now: h.clock.monotonic())
        let (_, tb) = h.connect()
        XCTAssertEqual(tb.messages("hello")[0]["role"] as? String, "view")
    }

    func testAControllerThatIsStillTalkingKeepsControlFromItsOwnSession() {
        let h = HubHarness()
        let session = h.session()
        let (a, ta) = h.connect(session: session)
        h.clock.advance(by: 5)
        h.hub.received(text: #"{"t":"ping","c":1}"#, from: a)
        let (_, tb) = h.connect(session: session)   // a second tab of the same browser
        XCTAssertEqual(tb.messages("hello")[0]["role"] as? String, "view")
        XCTAssertNotEqual(ta.messages("state").last?["controller"] as? Bool, false)
    }

    func testControlPassesToAWaitingConnectionOfTheSameSessionWhenTheControllerLeaves() {
        let h = HubHarness()
        let session = h.session()
        let (a, _) = h.connect(session: session)
        let (_, tOther) = h.connect()                               // another session that asked first
        let (_, tViewer) = h.connect(session: session, role: "view") // same session, never asked
        let (b, tb) = h.connect(session: session)
        XCTAssertEqual(tb.messages("hello")[0]["role"] as? String, "view")
        h.hub.detached(a, code: 1001)
        XCTAssertEqual(tb.messages("state").last?["controller"] as? Bool, true)
        XCTAssertEqual(tOther.messages("state").last?["controller"] as? Bool, false)
        XCTAssertEqual(tViewer.messages("state").last?["controller"] as? Bool, false)
        // A connection that gave control up does not inherit it.
        h.hub.received(text: #"{"t":"ctl","a":"release"}"#, from: b)
        let (c, _) = h.connect(session: session)
        h.hub.detached(c, code: 1001)
        XCTAssertEqual(tb.messages("state").last?["controller"] as? Bool, false)
    }

    // MARK: Rate adaptation input (review: ack delay is not path delay, and history is not news)

    func testRateAdaptationIsFedTheDelayAboveThePathAndOnlyNewSamples() {
        let h = HubHarness()
        h.source.codecs = [.jpeg, .h264]
        let (client, _) = h.connect(codec: "h264")
        XCTAssertEqual(client.codec, .h264)
        var frame = FakeSource.jpegFrame()
        frame.format = StreamFormat(codec: .h264, codecString: "avc1.640028", width: 640, height: 400, description: Data([1, 2, 3]))
        func roundTrip(_ seconds: TimeInterval) {
            h.hub.deliver(frame)
            h.clock.advance(by: seconds)
            h.hub.received(text: #"{"t":"ack","seq":\#(client.seq)}"#, from: client)
        }
        // A far-away client: every ack takes 240 ms. That is the path, not a queue.
        for _ in 0..<6 { roundTrip(0.24) }
        h.hub.tick(now: h.clock.monotonic())
        XCTAssertEqual(h.source.feedback.last?.delay ?? -1, 0, accuracy: 1)
        XCTAssertEqual(h.source.feedback.last?.unacked, 0)
        // One large frame takes 3 s, then the screen is still.
        roundTrip(3)
        h.hub.tick(now: h.clock.monotonic())
        XCTAssertGreaterThan(h.source.feedback.last?.delay ?? 0, RateAdapt.congestedDelayMs, "a new sample well above the path")
        let fed = h.source.feedback.count
        for _ in 0..<6 {
            h.clock.advance(by: RateAdapt.stepInterval)
            h.hub.tick(now: h.clock.monotonic())
        }
        XCTAssertEqual(h.source.feedback.count, fed + 6)
        XCTAssertTrue(h.source.feedback[fed...].allSatisfy { $0.delay == nil && $0.unacked == 0 },
                      "without a new ack and with nothing outstanding the old estimate is not congestion: \(h.source.feedback[fed...])")
    }

    /// Review: an H.264 encoder that keeps failing must not leave its clients on a frozen picture.
    func testClientsFollowTheCodecsTheSourceOffers() {
        let h = HubHarness()
        h.source.codecs = [.h264, .jpeg]
        let (client, t) = h.connect(codec: "h264")
        XCTAssertEqual(client.codec, .h264)
        XCTAssertEqual(h.source.demands.last?.h264Clients, 1)
        h.source.codecs = [.jpeg]
        h.hub.frameSourceStatusDidChange(h.source)
        h.queue.sync {}
        XCTAssertEqual(client.codec, .jpeg)
        XCTAssertEqual(h.source.demands.last?.h264Clients, 0)
        XCTAssertEqual(h.source.demands.last?.jpegClients, 1)
        XCTAssertEqual(h.source.keyframeRequests.last, .jpeg)
        h.hub.deliver(FakeSource.jpegFrame())
        XCTAssertEqual(t.messages("config").last?["codec"] as? String, "jpeg")
        XCTAssertEqual(t.binaries.count, 1)
        // And back when the source offers H.264 again.
        h.source.codecs = [.h264, .jpeg]
        h.hub.frameSourceStatusDidChange(h.source)
        h.queue.sync {}
        XCTAssertEqual(client.codec, .h264)
        XCTAssertEqual(h.source.keyframeRequests.last, .h264)
    }

    func testViewOnlyRefusesInputAndControl() {
        let h = HubHarness(["--view-only"])
        let (client, t) = h.connect()
        XCTAssertEqual(t.messages("hello")[0]["role"] as? String, "view")
        XCTAssertEqual((t.messages("hello")[0]["caps"] as? [String: Any])?["input"] as? Bool, false)
        XCTAssertEqual(t.messages("state")[0]["input"] as? String, "view_only")
        h.hub.received(text: #"{"t":"b","g":1,"x":0.5,"y":0.5,"btn":0,"down":true}"#, from: client)
        h.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: client)
        XCTAssertEqual(t.messages("note").first?["why"] as? String, "view_only")
        XCTAssertEqual(t.messages("state").last?["controller"] as? Bool, false)
    }

    func testCleartextSessionsAreViewOnlyUnlessAllowed() {
        let h = HubHarness()
        let (client, t) = h.connect(.cleartext)
        XCTAssertEqual(t.messages("hello")[0]["role"] as? String, "view")
        XCTAssertEqual(t.messages("hello")[0]["conn"] as? String, "cleartext")
        XCTAssertEqual(t.messages("state")[0]["input"] as? String, "cleartext_view_only")
        h.hub.received(text: #"{"t":"m","g":1,"x":0.5,"y":0.5}"#, from: client)
        XCTAssertTrue(h.sink?.entries.isEmpty ?? false)

        let allowed = HubHarness(["--bind", "192.0.2.10", "--lan-allow-input"])
        let (_, t2) = allowed.connect(.cleartext)
        XCTAssertEqual(t2.messages("hello")[0]["role"] as? String, "control")
    }

    func testInputReachesTheSinkWithItsFields() {
        let h = HubHarness()
        let (client, _) = h.connect()
        h.hub.received(text: #"{"t":"m","g":1,"x":0.25,"y":0.75,"b":1}"#, from: client)
        h.hub.received(text: #"{"t":"b","g":1,"x":0.25,"y":0.75,"btn":0,"down":true,"n":2}"#, from: client)
        h.hub.received(text: #"{"t":"w","g":1,"x":0.5,"y":0.5,"dx":0,"dy":-120}"#, from: client)
        h.hub.received(text: #"{"t":"text","s":"hello"}"#, from: client)
        let entries = (h.sink?.entries ?? []).map { $0.serialized() }
        XCTAssertEqual(entries.count, 4)
        XCTAssertTrue(entries[0].contains(#""kind":"move""#) && entries[0].contains(#""x":0.25"#))
        XCTAssertTrue(entries[1].contains(#""kind":"button""#) && entries[1].contains(#""count":2"#))
        XCTAssertTrue(entries[2].contains(#""kind":"wheel""#) && entries[2].contains(#""dy":-120"#))
        XCTAssertTrue(entries[3].contains(#""s":"hello""#))
    }

    func testInputIsRefusedWhileTheHostSessionIsLocked() {
        let h = HubHarness()
        let (client, t) = h.connect()
        h.source.currentStatus.session = .locked
        h.hub.received(text: #"{"t":"k","vk":0,"down":true,"ch":"a"}"#, from: client)
        XCTAssertEqual(t.messages("note").first?["why"] as? String, "locked")
        XCTAssertTrue(h.sink?.entries.isEmpty ?? false)
    }

    func testInputIsRefusedWhileTheTargetIsNotVisible() {
        let h = HubHarness()
        let (client, t) = h.connect()
        for target in [TargetState.hidden, .noWindow, .notRunning] {
            h.source.currentStatus.target = target
            h.hub.received(text: #"{"t":"b","g":1,"x":0.5,"y":0.5,"btn":0,"down":true}"#, from: client)
        }
        XCTAssertEqual(t.messages("note").first?["why"] as? String, "outside_target")
        XCTAssertTrue(h.sink?.entries.isEmpty ?? false)
        h.source.currentStatus.target = .visible
        h.hub.received(text: #"{"t":"b","g":1,"x":0.5,"y":0.5,"btn":0,"down":true}"#, from: client)
        XCTAssertEqual(h.sink?.entries.count, 1)
    }

    func testAControllerThatFallsSilentHasItsKeysReleasedOnce() {
        let h = HubHarness()
        _ = h.connect()
        h.clock.advance(by: WireLimits.controllerSilenceRelease + 1)
        h.hub.tick(now: h.clock.monotonic())
        h.hub.tick(now: h.clock.monotonic())
        let flushes = (h.sink?.entries ?? []).filter { $0.serialized().contains("controller_silent") }
        XCTAssertEqual(flushes.count, 1)
    }

    func testTakeoverModeNeedsTheFlag() {
        let h = HubHarness()
        let (client, t) = h.connect()
        h.hub.received(text: #"{"t":"set","mode":"takeover"}"#, from: client)
        XCTAssertEqual(t.messages("note").first?["why"] as? String, "no_permission")
        XCTAssertEqual(t.messages("state").last?["mode"] as? String, "background")

        let allowed = HubHarness(["--allow-takeover"])
        let (c2, t2) = allowed.connect()
        allowed.hub.received(text: #"{"t":"set","mode":"takeover"}"#, from: c2)
        XCTAssertEqual(t2.messages("state").last?["mode"] as? String, "takeover")
        XCTAssertTrue(allowed.auditEvents.contains("mode_change"))
        XCTAssertEqual(t2.messages("state").last?["hover"] as? Bool, true)
        let (next, t3) = allowed.connect()
        allowed.hub.received(text: #"{"t":"ctl","a":"take"}"#, from: next)
        XCTAssertEqual(t3.messages("state").last?["mode"] as? String, "background")
        XCTAssertEqual(t3.messages("state").last?["hover"] as? Bool, false)
        allowed.hub.received(text: #"{"t":"set","mode":"takeover"}"#, from: next)
        allowed.hub.detached(next, code: 1001)
        XCTAssertEqual(t2.messages("state").last?["hover"] as? Bool, false)
    }

    func testOnlyControllerChangesSharedQualityAndReconnectingReadsTheCurrentPreset() {
        let h = HubHarness(["--fps", "24", "--max-scale", "1"])
        let (controller, ctl) = h.connect()
        let (viewer, view) = h.connect(role: "view")
        h.hub.received(text: #"{"t":"set","quality":"saver"}"#, from: viewer)
        XCTAssertEqual(view.messages("note").last?["why"] as? String, "not_controller")
        XCTAssertEqual(h.source.demands.last?.fps, 24)
        h.hub.received(text: #"{"t":"set","quality":"saver"}"#, from: controller)
        XCTAssertEqual(h.source.demands.last?.fps, 12)
        XCTAssertEqual(h.source.demands.last?.scale, .fixed(1))
        XCTAssertEqual(view.messages("state").last?["quality"] as? String, "saver")
        h.hub.detached(controller, code: 1001)
        let (next, joined) = h.connect()
        XCTAssertEqual(joined.messages("state").last?["quality"] as? String, "saver")
        h.hub.received(text: #"{"t":"set","quality":"detail"}"#, from: next)
        XCTAssertEqual(h.source.demands.last?.fps, 24)
        XCTAssertEqual(h.source.demands.last?.scale, .fixed(1))
        h.hub.received(text: #"{"t":"set","kbps":1200}"#, from: next)
        XCTAssertEqual(joined.messages("state").last?["quality"] as? String, "custom")
        h.hub.received(text: #"{"t":"set","quality":"host"}"#, from: next)
        XCTAssertNil(h.source.demands.last?.kbps)
        XCTAssertEqual(h.source.demands.last?.scale, .auto)
        XCTAssertEqual(view.messages("state").last?["quality"] as? String, "host")
        XCTAssertEqual(ctl.messages("state").last?["quality"] as? String, "saver")
    }

    func testQualityUsesOwnerCeilingsAndHostDefaultRestoresPinnedSettings() {
        let h = HubHarness(["--fps", "20", "--max-fps", "10", "--kbps", "500", "--max-kbps", "250", "--scale", "2"])
        let (controller, _) = h.connect()
        h.hub.received(text: #"{"t":"set","quality":"saver"}"#, from: controller)
        XCTAssertEqual(h.source.demands.last?.fps, 5)
        XCTAssertEqual(h.source.demands.last?.kbps, 200)
        XCTAssertEqual(h.source.demands.last?.scale, .fixed(1))
        h.hub.received(text: #"{"t":"set","quality":"host"}"#, from: controller)
        XCTAssertEqual(h.source.demands.last?.fps, 10)
        XCTAssertEqual(h.source.demands.last?.kbps, 250)
        XCTAssertEqual(h.source.demands.last?.scale, .fixed(2))
        let readOnly = HubHarness(["--view-only"])
        let (client, t) = readOnly.connect()
        readOnly.hub.received(text: #"{"t":"set","quality":"saver"}"#, from: client)
        XCTAssertEqual(t.messages("note").last?["why"] as? String, "view_only")
        XCTAssertEqual(t.messages("state").last?["quality"] as? String, "host")
    }

    func testWindowSizeRequestRequiresOptInControllerAndRunningSessionAndIsRateLimited() {
        let match = #"{"t":"resize","a":"match","g":1,"w":800,"h":600}"#
        let disabled = HubHarness()
        let (disabledClient, disabledTransport) = disabled.connect()
        disabled.hub.received(text: match, from: disabledClient)
        XCTAssertEqual(disabledTransport.messages("note").last?["why"] as? String, "view_only")
        let h = HubHarness(["--allow-window-resize"])
        let (controller, ctl) = h.connect()
        let (viewer, view) = h.connect(role: "view")
        h.hub.received(text: match, from: viewer)
        XCTAssertEqual(view.messages("note").last?["why"] as? String, "not_controller")
        h.source.currentStatus.session = .locked
        h.hub.received(text: match, from: controller)
        XCTAssertEqual(ctl.messages("note").last?["why"] as? String, "locked")
        h.clock.advance(by: 2)
        h.source.currentStatus.session = .ok
        h.hub.received(text: match, from: controller)
        XCTAssertEqual(ctl.messages("note").last?["why"] as? String, "stale_geom")
        h.clock.advance(by: 2)
        h.hub.deliver(FakeSource.jpegFrame(geometry: 1))
        h.hub.received(text: match, from: controller)
        h.queue.sync {} // the recording sink's asynchronous refusal precedes the rate-limit note
        h.hub.received(text: match, from: controller)
        XCTAssertEqual(ctl.messages("note").last?["why"] as? String, "rate")
    }

    // MARK: Sessions and shutdown

    func testEndingASessionSendsByeAndCloses4001() {
        let h = HubHarness()
        let session = h.session()
        let (_, mine) = h.connect(session: session)
        let (_, same) = h.connect(session: session, role: "view")
        let (_, other) = h.connect(role: "view")
        h.hub.endSessions([session.id], why: .logout)
        for t in [mine, same] {
            XCTAssertEqual(t.messages("bye").first?["why"] as? String, "logout")
            XCTAssertEqual(t.closed?.code, WSCloseCode.sessionEnded)
        }
        XCTAssertNil(other.closed)
        XCTAssertEqual(h.hub.clientCount, 1)
    }

    func testAnIdleSessionIsEndedByTheTimer() {
        let h = HubHarness(["--idle-timeout-min", "1"])
        let (client, t) = h.connect()
        h.clock.advance(by: 50)
        // ping is not user activity.
        h.hub.received(text: #"{"t":"ping","c":1}"#, from: client)
        h.hub.tick(now: h.clock.monotonic())
        XCTAssertNil(t.closed)
        h.clock.advance(by: 15)
        h.hub.tick(now: h.clock.monotonic())
        XCTAssertEqual(t.messages("bye").first?["why"] as? String, "expired")
        XCTAssertEqual(t.closed?.code, WSCloseCode.sessionEnded)
    }

    func testUserActivityKeepsTheSessionAlive() {
        let h = HubHarness(["--idle-timeout-min", "1"])
        let (client, t) = h.connect()
        h.clock.advance(by: 50)
        h.hub.received(text: #"{"t":"ua"}"#, from: client)
        h.clock.advance(by: 50)
        h.hub.tick(now: h.clock.monotonic())
        XCTAssertNil(t.closed)
    }

    func testShutdownSaysByeAndCloses4003() {
        let h = HubHarness()
        let (_, t) = h.connect()
        h.hub.shutdown()
        XCTAssertEqual(t.messages("bye").first?["why"] as? String, "shutdown")
        XCTAssertEqual(t.closed?.code, WSCloseCode.shutdown)
        XCTAssertTrue(h.source.stopped)
        h.hub.deliver(FakeSource.jpegFrame())
        XCTAssertTrue(t.binaries.isEmpty)
    }

    func testStatusDocumentHasTheStateAndTheClientCount() {
        let h = HubHarness()
        let session = h.session()
        _ = h.connect(session: session)
        let text = h.hub.statusDocument(for: session).serialized()
        XCTAssertTrue(text.contains(#""clients":1"#))
        XCTAssertTrue(text.contains(#""controller":true"#))
        XCTAssertFalse(text.contains(#""t":"#))
    }
}
