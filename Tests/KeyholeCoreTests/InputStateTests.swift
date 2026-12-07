import XCTest
import CoreGraphics
@testable import KeyholeCore

final class TextPlanTests: XCTestCase {
    private func plan(_ units: [UInt16]) -> TextPlan? {
        if case .success(let p) = TextPlan.sanitize(units: units) { return p }
        return nil
    }

    func testPlainTextPassesUnchanged() {
        guard case .success(let p) = TextPlan.sanitize("Hello, w\u{F6}rld \u{4E2D}\u{6587} \u{1F600}") else { return XCTFail() }
        XCTAssertEqual(p.string, "Hello, w\u{F6}rld \u{4E2D}\u{6587} \u{1F600}")
        XCTAssertFalse(p.removedNewlines)
        XCTAssertFalse(p.removedAnything)
    }

    func testNewlinesAndTabsAreRemovedAndReported() {
        for separator: [UInt16] in [[0x0A], [0x0D], [0x0D, 0x0A], [0x09], [0x2028], [0x2029]] {
            let p = plan([0x61] + separator + [0x62])
            XCTAssertEqual(p?.units, [0x61, 0x62], "\(separator)")
            XCTAssertEqual(p?.removedNewlines, true)
            XCTAssertEqual(p?.removedAnything, true)
        }
    }

    func testAShellCommandCannotBeSubmitted() {
        guard case .success(let p) = TextPlan.sanitize("rm -rf x\nexit\r\n") else { return XCTFail() }
        XCTAssertEqual(p.string, "rm -rf xexit")
        XCTAssertFalse(p.units.contains(0x0A))
        XCTAssertFalse(p.units.contains(0x0D))
    }

    func testControlCharactersAreRemoved() {
        var input: [UInt16] = [0x41]
        input += Array(0x00...0x1F)
        input += Array(0x7F...0x9F)
        input.append(0x42)
        let p = plan(input)
        XCTAssertEqual(p?.units, [0x41, 0x42])
        XCTAssertEqual(p?.removedAnything, true)
    }

    func testEscapeAloneIsNotANewlineReport() {
        let p = plan([0x61, 0x1B, 0x62])
        XCTAssertEqual(p?.units, [0x61, 0x62])
        XCTAssertEqual(p?.removedNewlines, false)
        XCTAssertEqual(p?.removedAnything, true)
    }

    func testAppKitFunctionKeyRangeIsRemoved() {
        // U+F700...U+F8FF are NSEvent function-key code points: an injected U+F700 is an Up arrow.
        for unit: UInt16 in [0xF700, 0xF701, 0xF702, 0xF703, 0xF704, 0xF728, 0xF72B, 0xF739, 0xF8FF] {
            XCTAssertEqual(plan([0x61, unit, 0x62])?.units, [0x61, 0x62], String(unit, radix: 16))
        }
        // The neighbours on both sides stay.
        XCTAssertEqual(plan([0xF6FF])?.units, [0xF6FF])
        XCTAssertEqual(plan([0xF900])?.units, [0xF900])
        for unit in UInt16(0xF700)...UInt16(0xF8FF) {
            XCTAssertNil(plan([unit]), "alone it leaves nothing: rejected as empty")
        }
    }

    func testInterlinearAnnotationCharactersAreRemoved() {
        XCTAssertEqual(plan([0x61, 0xFFF9, 0xFFFA, 0xFFFB, 0x62])?.units, [0x61, 0x62])
        XCTAssertEqual(plan([0xFFFC])?.units, [0xFFFC])
    }

    func testLoneSurrogatesAreRemoved() {
        XCTAssertEqual(plan([0x61, 0xD83D, 0x62])?.units, [0x61, 0x62], "lone high")
        XCTAssertEqual(plan([0x61, 0xDE00, 0x62])?.units, [0x61, 0x62], "lone low")
        XCTAssertEqual(plan([0xDE00, 0xD83D, 0x61])?.units, [0x61], "reversed pair")
        XCTAssertEqual(plan([0x61, 0xD83D])?.units, [0x61], "high at the end")
        XCTAssertEqual(plan([0xD83D, 0xD83D, 0xDE00])?.units, [0xD83D, 0xDE00], "the second high pairs")
        XCTAssertEqual(plan([0xD83D, 0xDE00])?.units, [0xD83D, 0xDE00])
        XCTAssertEqual(plan([0xD83D, 0xDE00])?.removedAnything, false)
    }

    func testEmptyResultIsRejected() {
        XCTAssertEqual(TextPlan.sanitize(""), .failure(.empty))
        XCTAssertEqual(TextPlan.sanitize("\n\r\n\t"), .failure(.empty))
        XCTAssertEqual(TextPlan.sanitize(units: [0xD800]), .failure(.empty))
        XCTAssertEqual(TextPlan.Rejection.empty.note, .textRejected)
    }

    func testLengthLimitIsInUTF16Units() {
        XCTAssertNotNil(plan([UInt16](repeating: 0x61, count: 4096)))
        XCTAssertEqual(TextPlan.sanitize(units: [UInt16](repeating: 0x61, count: 4097)), .failure(.tooLong))
        // 2048 emoji are 4096 units; one more is too long, although it is only 2049 characters.
        XCTAssertNotNil(plan(Array(String(repeating: "\u{1F600}", count: 2048).utf16)))
        XCTAssertEqual(TextPlan.sanitize(String(repeating: "\u{1F600}", count: 2049)), .failure(.tooLong))
        // The limit applies before sanitising: padding with removable characters does not help.
        XCTAssertEqual(TextPlan.sanitize(units: [UInt16](repeating: 0x0A, count: 5000) + [0x61]), .failure(.tooLong))
    }

    func testChunksOfSixteenUnits() {
        let p = plan([UInt16](repeating: 0x61, count: 40))
        XCTAssertEqual(p?.chunks.map(\.count), [16, 16, 8])
        XCTAssertEqual(plan([UInt16](repeating: 0x61, count: 16))?.chunks.map(\.count), [16])
        XCTAssertEqual(plan([UInt16](repeating: 0x61, count: 17))?.chunks.map(\.count), [16, 1])
        XCTAssertEqual(plan([0x61])?.chunks, [[0x61]])
    }

    func testChunksNeverSplitASurrogatePair() {
        // 15 BMP units, then an emoji whose pair would straddle the boundary.
        let units = [UInt16](repeating: 0x61, count: 15) + [0xD83D, 0xDE00] + [UInt16](repeating: 0x62, count: 5)
        let p = plan(units)
        XCTAssertEqual(p?.chunks.map(\.count), [15, 7])
        XCTAssertEqual(p?.chunks.flatMap { $0 }, units)
        // Only emoji: every chunk holds whole pairs.
        let emoji = Array(String(repeating: "\u{1F600}", count: 20).utf16)
        guard let q = plan(emoji) else { return XCTFail() }
        XCTAssertEqual(q.chunks.flatMap { $0 }, emoji)
        for chunk in q.chunks {
            XCTAssertLessThanOrEqual(chunk.count, 16)
            XCTAssertEqual(chunk.count % 2, 0)
            XCTAssertTrue((0xD800...0xDBFF).contains(chunk[0]))
            XCTAssertTrue((0xDC00...0xDFFF).contains(chunk[chunk.count - 1]))
        }
    }

    func testChunksConcatenateToTheSanitisedText() {
        var units: [UInt16] = []
        var seed: UInt32 = 12345
        for _ in 0..<3000 {
            seed = seed &* 1664525 &+ 1013904223
            let pick = seed >> 16
            if pick % 7 == 0 { units += [0xD83D, 0xDE00 + UInt16(pick % 64)] } else { units.append(0x20 + UInt16(pick % 90)) }
        }
        units = Array(units.prefix(4096))
        if let last = units.last, (0xD800...0xDBFF).contains(last) { units.removeLast() }
        guard let p = plan(units) else { return XCTFail() }
        XCTAssertEqual(p.chunks.flatMap { $0 }, p.units)
        XCTAssertTrue(p.chunks.allSatisfy { $0.count <= 16 && !$0.isEmpty })
        XCTAssertEqual(String(decoding: p.units, as: UTF16.self), p.string)
    }

    func testCustomChunkSize() {
        XCTAssertEqual(TextPlan.chunk([1, 2, 3, 4, 5], size: 2), [[1, 2], [3, 4], [5]])
        XCTAssertEqual(TextPlan.chunk([1, 2, 3], size: 0), [[1, 2], [3]], "a chunk is never smaller than a surrogate pair")
        XCTAssertEqual(TextPlan.chunk([], size: 16), [])
    }
}

final class InputEventTests: XCTestCase {
    func testConversionFromClientMessages() throws {
        XCTAssertEqual(InputEvent(try ClientMessage.parse(#"{"t":"m","g":3,"x":0.5,"y":0.25,"b":1,"mods":1}"#)),
                       .move(g: 3, x: 0.5, y: 0.25, buttons: 1, mods: .shift))
        XCTAssertEqual(InputEvent(try ClientMessage.parse(#"{"t":"b","g":3,"x":0.5,"y":0.25,"btn":2,"down":true,"n":2,"mods":0}"#)),
                       .button(g: 3, x: 0.5, y: 0.25, button: 2, down: true, count: 2, mods: []))
        XCTAssertEqual(InputEvent(try ClientMessage.parse(#"{"t":"w","g":3,"x":0.5,"y":0.25,"dx":-3,"dy":40,"mods":8}"#)),
                       .wheel(g: 3, x: 0.5, y: 0.25, dx: -3, dy: 40, mods: .command))
        XCTAssertEqual(InputEvent(try ClientMessage.parse(#"{"t":"k","vk":0,"down":true,"mods":8,"ch":"a"}"#)),
                       .key(vk: 0, down: true, mods: .command, isRepeat: false, ch: "a"))
        XCTAssertEqual(InputEvent(try ClientMessage.parse(#"{"t":"text","s":"hi"}"#)), .text("hi"))
        XCTAssertNil(InputEvent(try ClientMessage.parse(#"{"t":"idr"}"#)))
        XCTAssertNil(InputEvent(try ClientMessage.parse(#"{"t":"ua"}"#)))
        XCTAssertNil(InputEvent(try ClientMessage.parse(#"{"t":"ack","seq":1}"#)))
    }

    func testKinds() {
        XCTAssertEqual(InputEvent.move(g: 0, x: 0, y: 0, buttons: 0, mods: []).noteKind, .pointer)
        XCTAssertEqual(InputEvent.wheel(g: 0, x: 0, y: 0, dx: 0, dy: 0, mods: []).noteKind, .pointer)
        XCTAssertEqual(InputEvent.key(vk: 0, down: true, mods: [], isRepeat: false, ch: nil).noteKind, .key)
        XCTAssertEqual(InputEvent.text("a").noteKind, .text)
        XCTAssertEqual(InputEvent.text("a").kind, .text)
        XCTAssertEqual(InputEvent.button(g: 0, x: 0, y: 0, button: 0, down: true, count: 1, mods: []).kind, .button)
    }

    func testRateTable() {
        XCTAssertEqual(MessageKind.move.perSecond, 120)
        XCTAssertEqual(MessageKind.wheel.perSecond, 60)
        XCTAssertEqual(MessageKind.button.perSecond, 30)
        XCTAssertEqual(MessageKind.key.perSecond, 120)
        XCTAssertEqual(MessageKind.text.perSecond, 30)
        XCTAssertEqual(MessageKind.other.perSecond, 10)
        XCTAssertEqual(MessageKind.idr.perSecond, 1)
    }
}

final class InputValidatorTests: XCTestCase {
    func testSlidingWindow() {
        var rate = SlidingWindowRate(limit: 3, window: 1)
        XCTAssertTrue(rate.allow(now: 0))
        XCTAssertTrue(rate.allow(now: 0.1))
        XCTAssertTrue(rate.allow(now: 0.2))
        XCTAssertFalse(rate.allow(now: 0.9))
        XCTAssertFalse(rate.allow(now: 0.99))
        XCTAssertTrue(rate.allow(now: 1.0), "the entry from t = 0 has left the window")
        XCTAssertFalse(rate.allow(now: 1.05))
        XCTAssertTrue(rate.allow(now: 1.1))
        XCTAssertEqual(rate.count, 3)
    }

    func testSlidingWindowOverALongRun() {
        var rate = SlidingWindowRate(limit: 50, window: 1)
        var accepted = 0
        // 1000 attempts per second for 10 seconds.
        for i in 0..<10_000 where rate.allow(now: Double(i) / 1000) { accepted += 1 }
        XCTAssertEqual(accepted, 500)
    }

    func testRefusedAttemptsDoNotExtendTheWindow() {
        var rate = SlidingWindowRate(limit: 1, window: 1)
        XCTAssertTrue(rate.allow(now: 0))
        for i in 1..<10 { XCTAssertFalse(rate.allow(now: Double(i) / 10)) }
        XCTAssertTrue(rate.allow(now: 1))
    }

    private func burst(_ kind: MessageKind, count: Int, validator: inout InputValidator, at now: TimeInterval = 0) -> (accepted: Int, dropped: Int, notified: Int, closed: Int) {
        var result = (accepted: 0, dropped: 0, notified: 0, closed: 0)
        for _ in 0..<count {
            switch validator.check(kind: kind, now: now) {
            case .accept: result.accepted += 1
            case .drop(let notify): result.dropped += 1; if notify { result.notified += 1 }
            case .close: result.closed += 1
            }
        }
        return result
    }

    func testPerKindLimits() {
        for (kind, limit) in [(MessageKind.move, 120), (.wheel, 60), (.button, 30), (.key, 120), (.other, 10), (.idr, 1)] {
            var validator = InputValidator()
            let r = burst(kind, count: limit + 20, validator: &validator)
            XCTAssertEqual(r.accepted, limit, "\(kind)")
            XCTAssertEqual(r.dropped, 20, "\(kind)")
            XCTAssertEqual(r.closed, 0)
        }
    }

    func testDroppedMovesAreSilentOthersAreReported() {
        var validator = InputValidator()
        XCTAssertEqual(burst(.move, count: 150, validator: &validator).notified, 0)
        var second = InputValidator()
        let r = burst(.key, count: 150, validator: &second)
        XCTAssertEqual(r.notified, 30)
    }

    func testLanesAreIndependent() {
        var validator = InputValidator()
        _ = burst(.button, count: 40, validator: &validator)
        XCTAssertEqual(validator.check(kind: .key, now: 0), .accept)
        XCTAssertEqual(validator.check(kind: .move, now: 0), .accept)
    }

    func testMoreThan300MessagesInOneSecondCloses() {
        var validator = InputValidator()
        var verdicts: [InputValidator.Verdict] = []
        for i in 0..<301 {
            let kind: MessageKind = [.move, .key, .wheel, .button][i % 4]
            verdicts.append(validator.check(kind: kind, now: Double(i) * 0.003))
        }
        XCTAssertFalse(verdicts.dropLast().contains(.close))
        XCTAssertEqual(verdicts.last, .close)
    }

    func testThreeHundredPerSecondSustainedIsTolerated() {
        var validator = InputValidator()
        for i in 0..<3000 {
            // 100 moves, 100 keys, 50 wheel per second: 250 per second.
            let kind: MessageKind = i % 5 < 2 ? .move : (i % 5 < 4 ? .key : .wheel)
            XCTAssertEqual(validator.check(kind: kind, now: Double(i) / 250), .accept, "\(i)")
        }
    }

    func testLimitsRecoverAfterASecond() {
        var validator = InputValidator()
        _ = burst(.button, count: 30, validator: &validator, at: 0)
        XCTAssertEqual(validator.check(kind: .button, now: 0.5), .drop(notify: true))
        XCTAssertEqual(validator.check(kind: .button, now: 1.0), .accept)
    }

    func testTextUnitsBudget() {
        var validator = InputValidator()
        // A message as long as the cap is accepted although it exceeds one second's budget ...
        XCTAssertEqual(validator.check(kind: .text, textUnits: 4096, now: 0), .accept)
        // ... and then the lane is in debt for about two seconds.
        XCTAssertEqual(validator.check(kind: .text, textUnits: 10, now: 0.1), .drop(notify: true))
        XCTAssertEqual(validator.check(kind: .text, textUnits: 10, now: 1.0), .drop(notify: true))
        XCTAssertEqual(validator.check(kind: .text, textUnits: 10, now: 1.2), .accept)
    }

    func testTextUnitsAverageStaysNear2000PerSecond() {
        var validator = InputValidator()
        var units = 0
        // 20 messages of 500 units per second for 20 seconds: 10000 units per second offered.
        for i in 0..<400 where validator.check(kind: .text, textUnits: 500, now: Double(i) / 20) == .accept { units += 500 }
        XCTAssertLessThanOrEqual(units, 2000 * 20 + 2000 + 500)
        XCTAssertGreaterThanOrEqual(units, 2000 * 19)
    }

    func testTextMessageCountLimit() {
        var validator = InputValidator()
        var accepted = 0
        for _ in 0..<40 where validator.check(kind: .text, textUnits: 1, now: 0) == .accept { accepted += 1 }
        XCTAssertEqual(accepted, 30)
    }

    func testClientMessageOverload() throws {
        var validator = InputValidator()
        XCTAssertEqual(validator.check(try ClientMessage.parse(#"{"t":"text","s":"hello"}"#), now: 0), .accept)
        XCTAssertEqual(validator.check(try ClientMessage.parse(#"{"t":"ping","c":1}"#), now: 0), .accept)
        XCTAssertEqual(MessageKind(try ClientMessage.parse(#"{"t":"ua"}"#)), .other)
        XCTAssertEqual(MessageKind(try ClientMessage.parse(#"{"t":"ack","seq":1}"#)), .ack)
    }

    func testThreeBadMessagesInTenSecondsClose() {
        var validator = InputValidator()
        XCTAssertEqual(validator.badMessage(now: 0), .accept)
        XCTAssertEqual(validator.badMessage(now: 4), .accept)
        XCTAssertEqual(validator.badMessage(now: 9.9), .close)
    }

    func testBadMessagesSpreadOutDoNotClose() {
        var validator = InputValidator()
        for i in 0..<20 { XCTAssertEqual(validator.badMessage(now: Double(i) * 5.1), .accept) }
    }
}

final class InputBudgetTests: XCTestCase {
    func testJobLimit() {
        var budget = InputBudget()
        for _ in 0..<64 { XCTAssertEqual(budget.admit(.event, now: 0), .accepted) }
        XCTAssertEqual(budget.pendingJobs, 64)
        XCTAssertEqual(budget.admit(.event, now: 0), .overflow(close: false))
        budget.release(.event)
        XCTAssertEqual(budget.admit(.event, now: 0), .accepted)
    }

    func testTextUnitLimitIsSeparate() {
        var budget = InputBudget()
        XCTAssertEqual(budget.admit(.text(units: 4096), now: 0), .accepted)
        XCTAssertEqual(budget.admit(.text(units: 4096), now: 0), .accepted)
        XCTAssertEqual(budget.pendingTextUnits, 8192)
        XCTAssertEqual(budget.admit(.text(units: 1), now: 0), .overflow(close: false))
        XCTAssertEqual(budget.admit(.event, now: 0), .accepted, "text does not use pointer/key slots")
        budget.release(.text(units: 4096))
        XCTAssertEqual(budget.admit(.text(units: 4096), now: 0), .accepted)
        XCTAssertEqual(budget.admit(.text(units: -1), now: 0), .overflow(close: false))
    }

    func testThirdOverflowInTenSecondsCloses() {
        var budget = InputBudget(maxJobs: 1)
        XCTAssertEqual(budget.admit(.event, now: 0), .accepted)
        XCTAssertEqual(budget.admit(.event, now: 1), .overflow(close: false))
        XCTAssertEqual(budget.admit(.event, now: 2), .overflow(close: false))
        XCTAssertEqual(budget.admit(.event, now: 3), .overflow(close: true))
        XCTAssertEqual(budget.overflowTotal, 3)
    }

    func testOverflowsSpreadOutDoNotClose() {
        var budget = InputBudget(maxJobs: 1)
        _ = budget.admit(.event, now: 0)
        for i in 0..<10 { XCTAssertEqual(budget.admit(.event, now: Double(i) * 6), .overflow(close: false)) }
    }

    func testStaleness() {
        XCTAssertFalse(InputBudget.isStale(.event, enqueuedAt: 10, now: 11.5))
        XCTAssertTrue(InputBudget.isStale(.event, enqueuedAt: 10, now: 11.6))
        XCTAssertFalse(InputBudget.isStale(.text(units: 5), enqueuedAt: 10, now: 15))
        XCTAssertTrue(InputBudget.isStale(.text(units: 5), enqueuedAt: 10, now: 15.1))
    }

    func testReleaseNeverGoesNegative() {
        var budget = InputBudget()
        budget.release(.event)
        budget.release(.text(units: 50))
        XCTAssertEqual(budget.pendingJobs, 0)
        XCTAssertEqual(budget.pendingTextUnits, 0)
    }
}

/// Stands in for the event-posting backend: it only records what it was asked to post.
private struct RecordingBackend {
    var posted: [String] = []
    mutating func post(_ payload: String) { posted.append(payload) }
}

final class InputJobQueueTests: XCTestCase {
    /// The dequeue loop of the Host, reduced to its decisions: a job reaches the backend only when
    /// the queue hands it out as current.
    private func drain(_ queue: inout InputJobQueue<String>, into backend: inout RecordingBackend, now: TimeInterval) -> [InputJobQueue<String>.DropReason] {
        var drops: [InputJobQueue<String>.DropReason] = []
        while true {
            switch queue.next(now: now) {
            case .job(let job): backend.post(job.payload)
            case .dropped(_, let reason): drops.append(reason)
            case .empty: return drops
            }
        }
    }

    func testFIFO() {
        var queue = InputJobQueue<String>()
        var backend = RecordingBackend()
        for i in 0..<5 { XCTAssertEqual(queue.enqueue("job-\(i)", kind: .event, now: 0), .accepted) }
        XCTAssertEqual(queue.count, 5)
        XCTAssertTrue(drain(&queue, into: &backend, now: 0.1).isEmpty)
        XCTAssertEqual(backend.posted, ["job-0", "job-1", "job-2", "job-3", "job-4"])
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(queue.budget.pendingJobs, 0)
    }

    func testPauseWithAFullQueueYieldsZeroFurtherBackendCalls() {
        var queue = InputJobQueue<String>()
        var backend = RecordingBackend()
        // Fill the queue completely: 64 pointer/key jobs and 8192 text units.
        for i in 0..<64 { XCTAssertEqual(queue.enqueue("event-\(i)", kind: .event, now: 0), .accepted) }
        XCTAssertEqual(queue.enqueue("text-a", kind: .text(units: 4096), now: 0), .accepted)
        XCTAssertEqual(queue.enqueue("text-b", kind: .text(units: 4096), now: 0), .accepted)
        XCTAssertEqual(queue.enqueue("event-64", kind: .event, now: 0), .overflow(close: false))
        // Two jobs were already executed before the owner pressed Pause.
        if case .job(let job) = queue.next(now: 0.01) { backend.post(job.payload) }
        if case .job(let job) = queue.next(now: 0.02) { backend.post(job.payload) }
        XCTAssertEqual(backend.posted, ["event-0", "event-1"])

        // Pause input: flush.
        let discarded = queue.flush()
        XCTAssertEqual(discarded, 64)
        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual(queue.budget.pendingJobs, 0)
        XCTAssertEqual(queue.budget.pendingTextUnits, 0)

        // Nothing queued before the pause ever reaches the backend.
        XCTAssertTrue(drain(&queue, into: &backend, now: 0.03).isEmpty)
        XCTAssertEqual(backend.posted, ["event-0", "event-1"], "zero further backend calls")
    }

    func testAJobTakenBeforeAFlushIsNoLongerCurrent() {
        // A worker took a job (say, a text job between chunks) and the flush happens before it posts.
        var queue = InputJobQueue<String>()
        var backend = RecordingBackend()
        _ = queue.enqueue("text", kind: .text(units: 100), now: 0)
        guard case .job(let job) = queue.next(now: 0) else { return XCTFail() }
        XCTAssertTrue(queue.isCurrent(job))
        queue.flush()
        // Gate A is evaluated again immediately before every post.
        if queue.isCurrent(job) { backend.post(job.payload) }
        XCTAssertEqual(backend.posted, [])
        XCTAssertFalse(queue.isCurrent(job))
    }

    func testEpochAdvancesOnEveryFlush() {
        var queue = InputJobQueue<String>()
        XCTAssertEqual(queue.epoch, 0)
        queue.flush()
        queue.flush()
        XCTAssertEqual(queue.epoch, 2)
        _ = queue.enqueue("after", kind: .event, now: 0)
        guard case .job(let job) = queue.next(now: 0) else { return XCTFail() }
        XCTAssertEqual(job.epoch, 2)
        XCTAssertEqual(job.payload, "after")
    }

    func testOldJobsAreDroppedAtDequeue() {
        var queue = InputJobQueue<String>()
        var backend = RecordingBackend()
        _ = queue.enqueue("old-click", kind: .event, now: 0)
        _ = queue.enqueue("old-text", kind: .text(units: 10), now: 0)
        _ = queue.enqueue("fresh-click", kind: .event, now: 1.0)
        // The input thread was stuck for 2 s: the 2 s old click is not delivered late, text survives 5 s.
        XCTAssertEqual(drain(&queue, into: &backend, now: 2.0), [.tooOld])
        XCTAssertEqual(backend.posted, ["old-text", "fresh-click"])
        _ = queue.enqueue("very-old-text", kind: .text(units: 10), now: 2)
        XCTAssertEqual(drain(&queue, into: &backend, now: 7.5), [.tooOld])
        XCTAssertEqual(queue.budget.pendingTextUnits, 0)
    }

    func testBudgetIsReleasedAsJobsLeave() {
        var queue = InputJobQueue<String>()
        for i in 0..<64 { _ = queue.enqueue("e\(i)", kind: .event, now: 0) }
        XCTAssertEqual(queue.enqueue("x", kind: .event, now: 0), .overflow(close: false))
        _ = queue.next(now: 0)
        XCTAssertEqual(queue.enqueue("x", kind: .event, now: 0), .accepted)
        XCTAssertEqual(queue.count, 64)
    }

    func testLongRunKeepsOrderAndBounds() {
        var queue = InputJobQueue<Int>()
        var out: [Int] = []
        var next = 0
        for round in 0..<500 {
            // 1 ms per round: nothing waits long enough to go stale.
            let now = Double(round) * 0.001
            for _ in 0..<(round % 7 + 1) where queue.enqueue(next, kind: .event, now: now) == .accepted {
                next += 1
            }
            for _ in 0..<(round % 5 + 1) {
                if case .job(let job) = queue.next(now: now) { out.append(job.payload) }
            }
            XCTAssertLessThanOrEqual(queue.count, 64)
        }
        while case .job(let job) = queue.next(now: 0.5) { out.append(job.payload) }
        XCTAssertEqual(out.count, next)
        XCTAssertTrue(out == Array(0..<next), "jobs leave in the order they were accepted")
    }

    func testRepeatedOverflowAsksToClose() {
        var queue = InputJobQueue<String>(budget: InputBudget(maxJobs: 2))
        _ = queue.enqueue("a", kind: .event, now: 0)
        _ = queue.enqueue("b", kind: .event, now: 0)
        XCTAssertEqual(queue.enqueue("c", kind: .event, now: 0.1), .overflow(close: false))
        XCTAssertEqual(queue.enqueue("d", kind: .event, now: 0.2), .overflow(close: false))
        XCTAssertEqual(queue.enqueue("e", kind: .event, now: 0.3), .overflow(close: true))
    }
}

final class PointerGrabTests: XCTestCase {
    func testDownStartsAGrabAndUpEndsIt() {
        var grab = PointerGrab()
        XCTAssertFalse(grab.isActive)
        XCTAssertTrue(grab.down(windowId: 7, button: .left, at: CGPoint(x: 10, y: 20)))
        XCTAssertTrue(grab.isActive)
        guard case .drag(let g) = grab.route(hoverEnabled: false) else { return XCTFail() }
        XCTAssertEqual(g.windowId, 7)
        XCTAssertEqual(g.lastPoint, CGPoint(x: 10, y: 20))
        grab.moved(to: CGPoint(x: 30, y: 40))
        let ended = grab.up(button: .left)
        XCTAssertEqual(ended?.windowId, 7)
        XCTAssertEqual(ended?.lastPoint, CGPoint(x: 30, y: 40))
        XCTAssertFalse(grab.isActive)
    }

    func testUpWithoutAnAcceptedDownIsDropped() {
        var grab = PointerGrab()
        XCTAssertNil(grab.up(button: .left))
        XCTAssertTrue(grab.down(windowId: 1, button: .left, at: .zero))
        XCTAssertNil(grab.up(button: .right), "the other button's up does not end the grab")
        XCTAssertTrue(grab.isActive)
        XCTAssertNotNil(grab.up(button: .left))
        XCTAssertNil(grab.up(button: .left), "a second up is dropped")
    }

    func testSecondDownWhileGrabbedIsRefused() {
        var grab = PointerGrab()
        XCTAssertTrue(grab.down(windowId: 1, button: .left, at: .zero))
        XCTAssertFalse(grab.down(windowId: 2, button: .right, at: .zero))
        XCTAssertFalse(grab.down(windowId: 1, button: .left, at: .zero))
        XCTAssertEqual(grab.grab?.windowId, 1)
    }

    func testMovesWithoutAGrabNeedHover() {
        let grab = PointerGrab()
        XCTAssertEqual(grab.route(hoverEnabled: false), .drop)
        XCTAssertEqual(grab.route(hoverEnabled: true), .hover)
    }

    func testReleaseAll() {
        var grab = PointerGrab()
        XCTAssertNil(grab.releaseAll())
        _ = grab.down(windowId: 9, button: .right, at: CGPoint(x: 1, y: 2))
        XCTAssertEqual(grab.releaseAll()?.button, .right)
        XCTAssertFalse(grab.isActive)
        XCTAssertNil(grab.up(button: .right))
    }

    func testClampToWindowInsetOnePoint() {
        let window = CGRect(x: 100, y: 200, width: 300, height: 150)
        XCTAssertEqual(PointerGrab.clamp(CGPoint(x: 150, y: 250), to: window), CGPoint(x: 150, y: 250))
        XCTAssertEqual(PointerGrab.clamp(CGPoint(x: 0, y: 0), to: window), CGPoint(x: 101, y: 201))
        XCTAssertEqual(PointerGrab.clamp(CGPoint(x: 9999, y: 9999), to: window), CGPoint(x: 399, y: 349))
        XCTAssertEqual(PointerGrab.clamp(CGPoint(x: 100, y: 349.5), to: window), CGPoint(x: 101, y: 349))
        XCTAssertEqual(PointerGrab.clamp(CGPoint(x: -.infinity, y: .infinity), to: window), CGPoint(x: 101, y: 349))
        // The clamped point is always strictly inside the window.
        for p in [CGPoint(x: -5, y: 210), CGPoint(x: 400, y: 350), CGPoint(x: 250, y: 199)] {
            let c = PointerGrab.clamp(p, to: window)
            XCTAssertTrue(window.insetBy(dx: 0.5, dy: 0.5).contains(c))
        }
        // A degenerate window: the centre.
        XCTAssertEqual(PointerGrab.clamp(CGPoint(x: 0, y: 0), to: CGRect(x: 10, y: 10, width: 1, height: 1)), CGPoint(x: 10.5, y: 10.5))
    }
}

final class KeyStateTests: XCTestCase {
    func testDownUp() {
        var state = KeyState()
        XCTAssertEqual(state.down(vk: VK.a, flags: [.shift], route: .typed), .pressed)
        XCTAssertTrue(state.isDown(VK.a))
        let up = state.up(vk: VK.a)
        XCTAssertEqual(up?.vk, VK.a)
        XCTAssertEqual(up?.flags, [.shift], "the up carries the flags of its down")
        XCTAssertEqual(up?.route, .typed)
        XCTAssertTrue(state.isEmpty)
    }

    func testUpWithoutAnAcceptedDownIsDropped() {
        var state = KeyState()
        XCTAssertNil(state.up(vk: VK.a))
        _ = state.down(vk: VK.a, flags: [], route: .typed)
        XCTAssertNil(state.up(vk: VK.b))
        XCTAssertNotNil(state.up(vk: VK.a))
        XCTAssertNil(state.up(vk: VK.a))
    }

    func testSecondDownIsARepeat() {
        var state = KeyState()
        XCTAssertEqual(state.down(vk: VK.a, flags: [], route: .typed), .pressed)
        XCTAssertEqual(state.down(vk: VK.a, flags: [.command], route: .menuShortcut), .repeated)
        XCTAssertEqual(state.held.count, 1)
        XCTAssertEqual(state.held.first?.route, .typed, "the first down decides how the key is released")
    }

    func testHeldKeysAreBounded() {
        var state = KeyState()
        for vk in UInt16(0)..<16 { XCTAssertEqual(state.down(vk: vk, flags: [], route: .typed), .pressed) }
        XCTAssertEqual(state.down(vk: 40, flags: [], route: .typed), .refused)
        XCTAssertNil(state.up(vk: 40))
        _ = state.up(vk: 3)
        XCTAssertEqual(state.down(vk: 40, flags: [], route: .typed), .pressed)
    }

    func testReleaseAllReturnsEveryHeldKeyInOrder() {
        var state = KeyState()
        _ = state.down(vk: VK.a, flags: [], route: .typed)
        _ = state.down(vk: VK.left, flags: [.command], route: .menuShortcut)
        let released = state.releaseAll()
        XCTAssertEqual(released.map(\.vk), [VK.a, VK.left])
        XCTAssertTrue(state.isEmpty)
        XCTAssertTrue(state.releaseAll().isEmpty)
        XCTAssertNil(state.up(vk: VK.a))
    }
}
