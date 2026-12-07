import Foundation
import AppKit
import KeyholeCore

/// The activation ladder (design 9.4): bring an application to the front and verify that it got
/// there. Used by takeover (activate the target, restore the previous app) and by the side-effect
/// monitor's revert.
///
/// Keyhole is an accessory app that is never active, and under cooperative activation a request
/// from a non-active app may be ignored, so each rung is followed by polling the front process.
/// Which rung works on a given macOS is unverified; the self-test records it.
public final class Activation {
    public enum Rung: Int, Sendable, Codable, CaseIterable, Comparable {
        /// `NSRunningApplication.activate(from:options:)`.
        case cooperative = 1
        /// Accessibility: frontmost attribute on the app, raise action on the window.
        case accessibility = 2
        /// `_SLPSSetFrontProcessWithOptions` plus the make-key records. Takeover and restore only.
        case frontProcess = 3

        public static func < (a: Rung, b: Rung) -> Bool { a.rawValue < b.rawValue }
    }

    public enum Outcome: Sendable, Equatable {
        case alreadyFront
        case activated(Rung)
        case failed
    }

    public struct Step {
        public let rung: Rung
        public let run: (pid_t, UInt32?) -> Void

        public init(rung: Rung, run: @escaping (pid_t, UInt32?) -> Void) {
            self.rung = rung
            self.run = run
        }
    }

    public static let pollInterval: TimeInterval = 0.01
    public static let stepBudget: TimeInterval = 0.1
    public static let totalBudget: TimeInterval = 0.3

    private let steps: [Step]
    private let isFront: (pid_t, UInt32?) -> Bool
    private let clock: any KeyholeClock
    private let sleeper: Sleeper
    /// The rung that worked last time, for the host profile.
    public private(set) var lastRung: Rung?

    public init(steps: [Step], isFront: @escaping (pid_t, UInt32?) -> Bool, clock: any KeyholeClock,
                sleeper: @escaping Sleeper = { Thread.sleep(forTimeInterval: $0) }) {
        self.steps = steps.sorted { $0.rung < $1.rung }
        self.isFront = isFront
        self.clock = clock
        self.sleeper = sleeper
    }

    /// Runs the rungs up to `maxRung`, each followed by polling the front process for up to 100 ms,
    /// within 300 ms in total.
    public func activate(pid: pid_t, windowId: UInt32?, maxRung: Rung = .frontProcess) -> Outcome {
        if isFront(pid, windowId) { return .alreadyFront }
        let start = clock.monotonic()
        for step in steps where step.rung <= maxRung {
            guard clock.monotonic() - start < Activation.totalBudget else { break }
            step.run(pid, windowId)
            let stepStart = clock.monotonic()
            while true {
                if isFront(pid, windowId) {
                    lastRung = step.rung
                    return .activated(step.rung)
                }
                let now = clock.monotonic()
                if now - stepStart >= Activation.stepBudget || now - start >= Activation.totalBudget { break }
                sleeper(Activation.pollInterval)
            }
        }
        return .failed
    }

    /// The ladder over the real system.
    ///
    /// - Parameter accessibility: performs the Accessibility rung on the `ax` queue (the panel guard
    ///   owns every AX call); `nil` leaves the rung out.
    public static func live(skylight: SkyLight, poster: EventPoster, probe: SystemProbe, clock: any KeyholeClock,
                            accessibility: ((pid_t, UInt32?) -> Void)?) -> Activation {
        var steps = [Step(rung: .cooperative) { pid, _ in
            guard let app = NSRunningApplication(processIdentifier: pid) else { return }
            _ = app.activate(from: NSRunningApplication.current, options: [])
        }]
        if let accessibility {
            steps.append(Step(rung: .accessibility, run: accessibility))
        }
        if skylight.capabilities.has(.frontSet) {
            steps.append(Step(rung: .frontProcess) { _, windowId in
                guard let windowId, skylight.setFront(windowId: windowId) else { return }
                for record in EventFactory.makeKeyRecords(windowId: windowId) {
                    poster.postRecord(record, toWindow: windowId)
                }
            })
        }
        return Activation(steps: steps, isFront: { pid, windowId in
            skylight.isFront(pid: pid, windowId: windowId) ?? (probe.frontPid() == pid)
        }, clock: clock)
    }
}
