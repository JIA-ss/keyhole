import Foundation
import CoreGraphics
import CoreMedia
import ScreenCaptureKit
import KeyholeCore

/// Why a capture call did not succeed.
public enum CaptureFailure: Error, Equatable, CustomStringConvertible {
    /// Screen Recording is not granted; no ScreenCaptureKit call was made.
    case noPermission
    case timeout(String)
    case failed(String)
    /// ScreenCaptureKit does not list the target application (yet).
    case targetNotListed
    case noDisplay
    /// Somebody at the Mac ended the capture with the system's own control ("Stop Sharing").
    case userStopped

    public var description: String {
        switch self {
        case .noPermission: return "Screen Recording permission is missing"
        case .timeout(let what): return "\(what) timed out"
        case .failed(let what): return what
        case .targetNotListed: return "the target application is not capturable yet"
        case .noDisplay: return "no display"
        case .userStopped: return "the capture was stopped at the Mac"
        }
    }

    /// A short constant for the log (the framework's own error text is not logged).
    var logCode: StaticString {
        switch self {
        case .noPermission: return "no_permission"
        case .timeout: return "timeout"
        case .failed: return "failed"
        case .targetNotListed: return "target_not_listed"
        case .noDisplay: return "no_display"
        case .userStopped: return "user_stopped"
        }
    }
}

/// Every ScreenCaptureKit entry point goes through here (design 6.2, 3.2):
///
/// - **Permission guard.** Each call first requires `CGPreflightScreenCaptureAccess() == true`. If it
///   is false nothing is called, so `serve` never triggers a permission prompt.
/// - **First answer wins.** The framework's completion and a timeout race; whichever comes first is
///   reported, the other is ignored. A hung daemon cannot hang the caller.
/// - Shareable-content requests are serialised: callers that arrive while one is running share its
///   answer.
public final class SCKShim {
    public static let contentTimeout: TimeInterval = 5
    public static let streamTimeout: TimeInterval = 5
    public static let screenshotTimeout: TimeInterval = 2

    private typealias ContentWaiter = (queue: DispatchQueue, completion: (Result<SCShareableContent, CaptureFailure>) -> Void)
    private let lock = NSLock()
    private var contentWaiters: [ContentWaiter] = []
    private let timerQueue = DispatchQueue(label: "dev.keyhole.sck")

    public init() {
        // A command-line process has to touch CoreGraphics once before ScreenCaptureKit builds a filter.
        _ = CGMainDisplayID()
    }

    /// Read, never requested.
    public static var permitted: Bool { CGPreflightScreenCaptureAccess() }

    /// Runs `body`, which must call its argument once; reports the first of that call and the timeout
    /// on `queue`.
    private func race<T>(_ what: String, timeout: TimeInterval, queue: DispatchQueue,
                         completion: @escaping (Result<T, CaptureFailure>) -> Void,
                         _ body: (@escaping (Result<T, CaptureFailure>) -> Void) -> Void) {
        guard SCKShim.permitted else {
            queue.async { completion(.failure(.noPermission)) }
            return
        }
        let done = Locked(false)
        let finish: (Result<T, CaptureFailure>) -> Void = { result in
            let first = done.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if first { queue.async { completion(result) } }
        }
        timerQueue.asyncAfter(deadline: .now() + timeout) { finish(.failure(.timeout(what))) }
        body(finish)
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }

    /// `SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false)`.
    public func shareableContent(queue: DispatchQueue, completion: @escaping (Result<SCShareableContent, CaptureFailure>) -> Void) {
        lock.lock()
        contentWaiters.append((queue, completion))
        let isFirst = contentWaiters.count == 1
        lock.unlock()
        guard isFirst else { return }
        race("shareable content", timeout: SCKShim.contentTimeout, queue: timerQueue, completion: { [weak self] (result: Result<SCShareableContent, CaptureFailure>) in
            guard let self else { return }
            self.lock.lock()
            let waiters = self.contentWaiters
            self.contentWaiters = []
            self.lock.unlock()
            for waiter in waiters { waiter.queue.async { waiter.completion(result) } }
        }, { finish in
            SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
                if let content {
                    finish(.success(content))
                } else {
                    finish(.failure(.failed(error.map(SCKShim.describe) ?? "no shareable content")))
                }
            }
        })
    }

    public func start(_ stream: SCStream, queue: DispatchQueue, completion: @escaping (CaptureFailure?) -> Void) {
        race("startCapture", timeout: SCKShim.streamTimeout, queue: queue, completion: { (result: Result<Bool, CaptureFailure>) in
            if case .failure(let failure) = result { completion(failure) } else { completion(nil) }
        }, { finish in
            stream.startCapture { error in
                finish(error.map { .failure(.failed(SCKShim.describe($0))) } ?? .success(true))
            }
        })
    }

    /// Stopping needs no permission guard: a stream exists only when the guard passed before.
    public func stop(_ stream: SCStream, queue: DispatchQueue, completion: @escaping () -> Void) {
        let done = Locked(false)
        let finish = {
            let first = done.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if first { queue.async { completion() } }
        }
        // Both closures keep the stream object alive until the stop was answered or timed out: a
        // stream released while it is still stopping is not something to try on the daemon.
        timerQueue.asyncAfter(deadline: .now() + SCKShim.streamTimeout) {
            withExtendedLifetime(stream) { finish() }
        }
        stream.stopCapture { _ in
            withExtendedLifetime(stream) { finish() }
        }
    }

    public func update(_ stream: SCStream, configuration: SCStreamConfiguration, queue: DispatchQueue,
                       completion: @escaping (CaptureFailure?) -> Void) {
        race("updateConfiguration", timeout: SCKShim.streamTimeout, queue: queue, completion: { (result: Result<Bool, CaptureFailure>) in
            if case .failure(let failure) = result { completion(failure) } else { completion(nil) }
        }, { finish in
            stream.updateConfiguration(configuration) { error in
                finish(error.map { .failure(.failed(SCKShim.describe($0))) } ?? .success(true))
            }
        })
    }

    public func update(_ stream: SCStream, filter: SCContentFilter, queue: DispatchQueue,
                       completion: @escaping (CaptureFailure?) -> Void) {
        race("updateContentFilter", timeout: SCKShim.streamTimeout, queue: queue, completion: { (result: Result<Bool, CaptureFailure>) in
            if case .failure(let failure) = result { completion(failure) } else { completion(nil) }
        }, { finish in
            stream.updateContentFilter(filter) { error in
                finish(error.map { .failure(.failed(SCKShim.describe($0))) } ?? .success(true))
            }
        })
    }

    /// One still picture through the same filter and configuration as the stream (the stall probe).
    public func screenshot(filter: SCContentFilter, configuration: SCStreamConfiguration, queue: DispatchQueue,
                           completion: @escaping (Result<CVPixelBuffer, CaptureFailure>) -> Void) {
        screenshotSample(filter: filter, configuration: configuration, queue: queue) { result in
            switch result {
            case .success(let sample):
                if let buffer = CMSampleBufferGetImageBuffer(sample) {
                    completion(.success(buffer))
                } else {
                    completion(.failure(.failed("no picture")))
                }
            case .failure(let failure):
                completion(.failure(failure))
            }
        }
    }

    /// The same as a sample buffer (the mask refresh of the frame gate).
    public func screenshotSample(filter: SCContentFilter, configuration: SCStreamConfiguration, queue: DispatchQueue,
                                 completion: @escaping (Result<CMSampleBuffer, CaptureFailure>) -> Void) {
        race("screenshot", timeout: SCKShim.screenshotTimeout, queue: queue, completion: completion, { finish in
            SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: configuration) { sample, error in
                if let sample, CMSampleBufferGetImageBuffer(sample) != nil {
                    finish(.success(sample))
                } else {
                    finish(.failure(.failed(error.map(SCKShim.describe) ?? "no picture")))
                }
            }
        })
    }
}
