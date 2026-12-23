import Observation

/// One per notice in each window's Inbox. Each Inbox branch builds its own scroll container, so none
/// of this can live in the notice's row.
@Observable
final class InboxNoticeSceneState {
    var openedNotice: Notice?
    var showsArrivalTint = true
    var isAnnounced = false
}
