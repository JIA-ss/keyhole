import CoreGraphics
import CryptoKit
import Foundation
import KeyholeCore
import ScreenCaptureKit

struct PreviewWindow: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let bundleID: String
    let lockGeneration: UInt64
    let size: CGSize

    func rect(in snapshot: WindowSnapshot) -> CGRect? {
        snapshot.target.first { $0.id == id && $0.pid == pid && $0.layer == 0 && $0.cls == .standard }?.rect
    }
}

struct PreviewPicture {
    let jpeg: JPEGEncoder.Picture
    let rect: CGRect
    let digest: Data

    init(jpeg: JPEGEncoder.Picture, rect: CGRect) {
        self.jpeg = jpeg
        self.rect = rect
        // Hash on the capture queue, so each connection holds only a fixed-size comparison key.
        digest = Data(SHA256.hash(data: jpeg.data))
    }
}

enum PreviewGesture {
    case click(count: Int)
    case wheel(dx: Int32, dy: Int32)
}

enum PreviewCaptureResult {
    case picture(PreviewPicture), retryGeometry, ended
}

enum PreviewGeometryCheck: Equatable {
    case confirmed, changed, denied

    static func evaluate(_ window: PreviewWindow, expected: CGRect, observed: WindowSnapshot,
                         latest: WindowSnapshot) -> Self {
        guard let sampled = window.rect(in: observed), let newest = window.rect(in: latest) else { return .denied }
        return sampled == expected && newest == expected ? .confirmed : .changed
    }
}

protocol WindowGestureSink: AnyObject {
    func performPreviewGesture(_ gesture: PreviewGesture, in window: PreviewWindow, picture: CGRect,
        x: Double, y: Double, authorized: @escaping () -> Bool, completion: @escaping (NoteReason?) -> Void)
}

/// The opaque network tickets never contain any of the Mac's process/window identifiers.
protocol WindowPreviewProviding: AnyObject {
    var supportsWindowPreviews: Bool { get }
    func previewWindows(completion: @escaping ([PreviewWindow]) -> Void)
    func previewStillAllowed(_ window: PreviewWindow) -> Bool
    func previewPicture(_ window: PreviewWindow, maxEdge: Int,
                        completion: @escaping (PreviewCaptureResult) -> Void)
}

extension CaptureSource: WindowPreviewProviding {
    var supportsWindowPreviews: Bool {
        guard #available(macOS 14.2, *) else { return false }
        return previewGuard?.isAvailable == true
    }

    func previewStillAllowed(_ window: PreviewWindow) -> Bool {
        previewSessionAllows(window) && window.rect(in: windowTracker.latest) != nil
    }

    private func previewSessionAllows(_ window: PreviewWindow) -> Bool {
        guard supportsWindowPreviews, SCKShim.permitted, status.target == .visible, status.capture != .failed,
              previewSessionIsCurrent(window.lockGeneration), let group = targetGroup else { return false }
        return group.mainPid == window.pid && group.bundleId == window.bundleID && !group.hidden
    }

    func previewWindows(completion: @escaping ([PreviewWindow]) -> Void) {
        previewQueue.async {
            guard let guarder = self.previewGuard, self.supportsWindowPreviews, let group = self.targetGroup,
                  let bundle = group.bundleId else { completion([]); return }
            let generation = self.previewLockGeneration
            let snapshot = self.windowTracker.snapshotNow(requiringOwnSample: true)
            let candidates = snapshot.target.filter { $0.pid == group.mainPid && $0.layer == 0 && $0.cls == .standard }
            let windows = candidates.prefix(8).compactMap { candidate -> PreviewWindow? in
                let window = PreviewWindow(id: candidate.id, pid: group.mainPid, bundleID: bundle,
                                           lockGeneration: generation, size: candidate.rect.size)
                guard self.previewStillAllowed(window),
                      guarder.classifyNow(windowId: candidate.id, pid: group.mainPid) == .standard else { return nil }
                return window
            }
            completion(windows)
        }
    }

    func previewPicture(_ window: PreviewWindow, maxEdge: Int, completion: @escaping (PreviewCaptureResult) -> Void) {
        guard #available(macOS 14.2, *), previewStillAllowed(window) else { completion(.ended); return }
        previewShim.shareableContent(queue: previewQueue) { result in
            guard case .success(let content) = result,
                  let sc = content.windows.first(where: { $0.windowID == window.id && $0.isOnScreen &&
                  $0.owningApplication?.processID == window.pid && $0.owningApplication?.bundleIdentifier == window.bundleID })
            else { completion(.ended); return }
            let captureRect = sc.frame
            func confirm() -> Bool {
                switch self.previewConfirmed(window, expectedRect: captureRect) {
                case .confirmed: return true
                case .changed: completion(.retryGeometry)
                case .denied: completion(.ended)
                }
                return false
            }
            guard confirm() else { return }
            let filter = SCContentFilter(desktopIndependentWindow: sc)
            let settings = SCStreamConfiguration()
            let scale = min(Double(filter.pointPixelScale), Double(maxEdge) / max(1, max(captureRect.width, captureRect.height)))
            settings.width = max(1, Int((captureRect.width * scale).rounded()))
            settings.height = max(1, Int((captureRect.height * scale).rounded()))
            settings.showsCursor = false
            settings.capturesAudio = false
            settings.includeChildWindows = false
            settings.ignoreShadowsSingleWindow = true
            self.previewShim.screenshot(filter: filter, configuration: settings, queue: self.previewQueue) { sample in
                guard case .success(let buffer) = sample else { completion(.ended); return }
                guard confirm() else { return }
                guard let jpeg = JPEGEncoder.encode(buffer, quality: self.previewJPEGQuality, maxEdge: maxEdge) else {
                    completion(.ended); return
                }
                completion(.picture(PreviewPicture(jpeg: jpeg, rect: captureRect)))
            }
        }
    }

    private func previewConfirmed(_ window: PreviewWindow, expectedRect: CGRect) -> PreviewGeometryCheck {
        guard previewGuard?.classifyNow(windowId: window.id, pid: window.pid) == .standard else { return .denied }
        let fresh = windowTracker.snapshotNow(requiringOwnSample: true)
        guard previewSessionAllows(window) else { return .denied }
        return .evaluate(window, expected: expectedRect, observed: fresh, latest: windowTracker.latest)
    }
}
