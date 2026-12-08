import CoreGraphics
import Foundation
import KeyholeCore
import ScreenCaptureKit

struct PreviewWindow: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let bundleID: String
    let lockGeneration: UInt64
    let size: CGSize
}

/// The opaque network tickets never contain any of the Mac's process/window identifiers.
protocol WindowPreviewProviding: AnyObject {
    var supportsWindowPreviews: Bool { get }
    func previewWindows(completion: @escaping ([PreviewWindow]) -> Void)
    func previewStillAllowed(_ window: PreviewWindow) -> Bool
    func previewPicture(_ window: PreviewWindow, maxEdge: Int,
                        completion: @escaping (JPEGEncoder.Picture?) -> Void)
}

extension CaptureSource: WindowPreviewProviding {
    var supportsWindowPreviews: Bool {
        guard #available(macOS 14.2, *) else { return false }
        return previewGuard?.isAvailable == true
    }

    func previewStillAllowed(_ window: PreviewWindow) -> Bool {
        guard supportsWindowPreviews, SCKShim.permitted, status.target == .visible, status.capture != .failed,
              previewSessionIsCurrent(window.lockGeneration), let group = targetGroup else { return false }
        return group.mainPid == window.pid && group.bundleId == window.bundleID && !group.hidden &&
            windowTracker.latest.target.contains { $0.id == window.id && $0.pid == window.pid && $0.layer == 0 && $0.cls == .standard }
    }

    func previewWindows(completion: @escaping ([PreviewWindow]) -> Void) {
        previewQueue.async {
            guard let guarder = self.previewGuard, self.supportsWindowPreviews, let group = self.targetGroup,
                  let bundle = group.bundleId else { completion([]); return }
            let generation = self.previewLockGeneration
            let candidates = self.windowTracker.snapshotNow().target.filter { $0.pid == group.mainPid && $0.layer == 0 && $0.cls == .standard }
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

    func previewPicture(_ window: PreviewWindow, maxEdge: Int, completion: @escaping (JPEGEncoder.Picture?) -> Void) {
        guard #available(macOS 14.2, *), previewStillAllowed(window) else { completion(nil); return }
        previewShim.shareableContent(queue: previewQueue) { result in
            guard case .success(let content) = result,
                  let sc = content.windows.first(where: { $0.windowID == window.id && $0.isOnScreen &&
                      $0.owningApplication?.processID == window.pid && $0.owningApplication?.bundleIdentifier == window.bundleID }),
                  self.previewConfirmed(window) else { completion(nil); return }
            let filter = SCContentFilter(desktopIndependentWindow: sc)
            let settings = SCStreamConfiguration()
            let scale = min(Double(filter.pointPixelScale), Double(maxEdge) / max(1, max(sc.frame.width, sc.frame.height)))
            settings.width = max(1, Int((sc.frame.width * scale).rounded()))
            settings.height = max(1, Int((sc.frame.height * scale).rounded()))
            settings.showsCursor = false
            settings.capturesAudio = false
            settings.includeChildWindows = false
            settings.ignoreShadowsSingleWindow = true
            self.previewShim.screenshot(filter: filter, configuration: settings, queue: self.previewQueue) { sample in
                guard case .success(let buffer) = sample, self.previewConfirmed(window) else { completion(nil); return }
                completion(JPEGEncoder.encode(buffer, quality: self.previewJPEGQuality, maxEdge: maxEdge))
            }
        }
    }

    private func previewConfirmed(_ window: PreviewWindow) -> Bool {
        _ = windowTracker.snapshotNow()
        return previewStillAllowed(window) && previewGuard?.classifyNow(windowId: window.id, pid: window.pid) == .standard
    }
}
