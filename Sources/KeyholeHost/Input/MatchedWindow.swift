import Foundation
import KeyholeCore

/// Receipt for a one-shot change. Only the same process instance and unchanged window may be restored.
struct MatchedWindow: Equatable {
    let pid: pid_t
    let process: ProcessStamp
    let id: UInt32
    let origin: CGPoint
    let original: CGSize
    let applied: CGSize

    func stillMatches(_ window: WindowRect?, pid currentPID: pid_t?, process currentStamp: ProcessStamp?) -> Bool {
        currentPID == pid && currentStamp == process && window?.pid == pid && window?.id == id
            && window?.cls == .standard && window?.rect.origin == origin && window?.rect.size == applied
    }

    /// Keep the window on its current display without moving its top-left corner.
    static func size(width: Int, height: Int, from rect: CGRect, on display: CGRect) -> CGSize? {
        guard rect.minX >= display.minX, rect.minY >= display.minY, rect.intersects(display) else { return nil }
        let w = min(CGFloat(width), floor(display.maxX - rect.minX))
        let h = min(CGFloat(height), floor(display.maxY - rect.minY))
        guard w >= 320, h >= 180 else { return nil }
        return CGSize(width: w, height: h)
    }
}
