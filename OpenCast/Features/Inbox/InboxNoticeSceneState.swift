import Observation
import SwiftUI

/// One per window's Inbox. Each Inbox branch builds its own scroll container, so nothing about the
/// notice can live in its row.
@Observable
final class InboxNoticeSceneState {
    enum Choice {
        case act(ruleID: String)
        case dismiss
    }

    let id = UUID()
    /// By row, not a flag: a new container's row can appear before the old one's disappears.
    var visibleRowIDs: Set<UUID> = []
    var isPressed = false
    var isDismissShowing = false
    var isGridScrolling = false
    var openedNotice: Notice?
    var pendingChoice: Choice?
    var showsArrivalTint = true
}
