import SwiftUI

struct InboxNoticeButton: View {
    let notice: Notice
    let state: InboxNoticeSceneState
    var showsChevron = true

    var body: some View {
        Button(action: open) {
            NoticeRowContent(notice: notice, showsChevron: showsChevron)
        }
        .buttonStyle(InboxNoticeButtonStyle())
        .accessibilityLabel("Tip from opencast: \(notice.title). \(notice.summary)")
        .accessibilityIdentifier("inbox-notice-\(notice.id)")
        .onAppear(perform: announceOnce)
    }

    private func open() {
        state.openedNotice = notice
    }

    private func announceOnce() {
        guard !state.isAnnounced else {
            return
        }
        state.isAnnounced = true
        AccessibilityNotification.Announcement("Tip from opencast: \(notice.title). At the top of the Inbox.").post()
    }
}
