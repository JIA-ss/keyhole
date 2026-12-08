import Foundation
import XCTest
import KeyholeCore
@testable import KeyholeHost

final class AppAudioTests: XCTestCase {
    func testOnlyLiveSubscribedSocketReceivesTheCurrentTargetsAudio() {
        let h = HubHarness(["--allow-audio"])
        h.source.audioGeneration = 7
        let (client, receiver) = h.connect(role: "view")
        let (_, silent) = h.connect(session: client.session, role: "view")
        let (waiting, unopened) = h.connect(hello: false)
        let pcm = Data([0, 64])
        func produce(_ generation: Int = 7, since: Double? = nil, source: FakeSource? = nil) {
            h.hub.frameSource(source ?? h.source, audio: pcm, capturedAt: since ?? h.clock.monotonic(), generation: generation)
            h.queue.sync {}
        }
        XCTAssertEqual((receiver.messages("hello").first?["caps"] as? [String: Any])?["audio"] as? Bool, true)
        h.hub.received(text: #"{"t":"set","audio":true,"audioId":123}"#, from: client)
        XCTAssertEqual(h.source.demands.last?.audioRequested, true)
        produce(6)
        produce(since: h.clock.monotonic() - 0.01)
        let unrelated = FakeSource()
        unrelated.audioGeneration = 7
        produce(source: unrelated)
        h.source.currentStatus.session = .locked
        produce()
        h.source.currentStatus.session = .ok
        receiver.pendingBytes = 30_000
        produce()
        receiver.pendingBytes = 0
        XCTAssertTrue(receiver.binaries.isEmpty)
        produce()
        XCTAssertEqual(receiver.binaries, [Data([3, 1, 1, 0, 123, 0, 0, 0, 0, 64])])
        XCTAssertTrue(silent.binaries.isEmpty)
        XCTAssertTrue(unopened.binaries.isEmpty)
        h.hub.detached(waiting, code: 1000)
        h.hub.received(text: #"{"t":"set","paused":true}"#, from: client)
        h.hub.received(text: #"{"t":"set","paused":false}"#, from: client)
        produce()
        XCTAssertEqual(h.source.demands.last?.audioRequested, false)
        XCTAssertEqual(receiver.binaries.count, 1)
        h.hub.received(text: #"{"t":"set","audio":true,"audioId":124}"#, from: client)
        h.clock.advance(by: WireLimits.sessionIdleTimeout + 1)
        produce()
        XCTAssertEqual(receiver.binaries.count, 1)
        h.hub.detached(client, code: 1000)
        XCTAssertEqual(h.source.demands.last?.audioRequested, false)
    }

    func testHostOptInAndSourceCapabilityAreBothRequired() {
        for enabled in [false, true] {
            let h = HubHarness(enabled ? ["--allow-audio"] : [])
            h.source.audioGeneration = enabled ? nil : 2
            let (client, receiver) = h.connect()
            h.hub.received(text: #"{"t":"set","audio":true,"audioId":1}"#, from: client)
            XCTAssertNil((receiver.messages("hello").first?["caps"] as? [String: Any])?["audio"])
            XCTAssertEqual(h.source.demands.last?.audioRequested, false)
        }
    }
}
