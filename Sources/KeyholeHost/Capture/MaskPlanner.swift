import Foundation
import CoreGraphics

/// Decides which windows a captured picture has to black out (design 6.4 step 4, 6.6).
///
/// The window list is read when a frame reaches the gate, so it is newer than the frame. A window
/// that needs a mask and is in the list is masked; that direction is safe by itself. The other
/// direction is not: when the list no longer has the window, the frame may still show it, because
/// it was composited before the window went away. So a window that left the list (or moved) stays
/// masked on every picture whose content is not clearly newer than the first list without it.
///
/// "Newer" is judged by the capture time of the content, never by counting frames and never by
/// waiting a fixed time and then showing an old picture: at 5 frames per second one frame interval
/// is longer than any fixed delay that would be pleasant at 30.
///
/// Rectangles are global points; the gate converts them for the frame at hand.
struct MaskPlanner {
    /// How much newer than the list the content has to be. The presentation time stamp of a frame
    /// and our read of the window list are two clocks read at two moments; a frame is trusted to
    /// be without the window when its content is this much later than the list that lacked it.
    static let margin: TimeInterval = 0.1
    /// Holds kept apart; more than this are merged into one rectangle with the latest deadline.
    static let maxHolds = 16

    struct Hold: Equatable {
        var rect: CGRect
        /// Pictures with content up to this time (monotonic seconds) still black the rectangle out.
        var until: TimeInterval
    }

    /// The windows of the newest list that need a mask.
    private(set) var needed: [CGRect] = []
    private(set) var holds: [Hold] = []

    /// A window list read at `listAt` needs `rects` masked.
    mutating func observe(needed rects: [CGRect], listAt: TimeInterval) {
        let gone = needed.filter { !rects.contains($0) }
        for rect in gone {
            if let index = holds.firstIndex(where: { $0.rect == rect }) {
                holds[index].until = max(holds[index].until, listAt + MaskPlanner.margin)
            } else {
                holds.append(Hold(rect: rect, until: listAt + MaskPlanner.margin))
            }
        }
        if holds.count > MaskPlanner.maxHolds {
            let union = holds.reduce(CGRect.null) { $0.union($1.rect) }
            holds = [Hold(rect: union, until: holds.map(\.until).max() ?? listAt + MaskPlanner.margin)]
        }
        needed = rects
    }

    /// What a picture with content of `contentAt` has to black out. `nil` means the time is not
    /// known: the picture is taken to be as old as it can be.
    func rects(contentAt: TimeInterval?) -> [CGRect] {
        var out = needed
        for hold in holds where (contentAt ?? -.infinity) <= hold.until && !out.contains(hold.rect) {
            out.append(hold.rect)
        }
        return out
    }

    /// A picture with content of `contentAt` went through: pictures come in order, so holds that
    /// ended before it are over for good.
    mutating func passed(contentAt: TimeInterval) {
        holds.removeAll { $0.until < contentAt }
    }

    /// Whether a picture taken at `now` would still be held.
    func holding(at now: TimeInterval) -> Bool {
        holds.contains { now <= $0.until }
    }

    mutating func reset() {
        needed = []
        holds = []
    }
}
