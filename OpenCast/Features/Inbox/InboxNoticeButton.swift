import SwiftUI

struct InboxNoticeButton: View {
    @State private var rowID = UUID()

    let notice: Notice
    @Bindable var state: InboxNoticeSceneState
    var showsChevron = true

    var body: some View {
        Button(action: open) {
            NoticeRowContent(notice: notice, showsChevron: showsChevron)
        }
        .buttonStyle(InboxNoticeButtonStyle(isPressed: $state.isPressed))
        .accessibilityLabel("\(notice.kind.label) from opencast: \(notice.title). \(notice.summary)")
        .accessibilityIdentifier("inbox-notice-\(notice.id)")
        .onScrollVisibilityChange(threshold: 0.5) { isVisible in
            if isVisible {
                state.visibleRowIDs.insert(rowID)
            } else {
                state.visibleRowIDs.remove(rowID)
            }
        }
        .onDisappear {
            state.visibleRowIDs.remove(rowID)
            state.isPressed = false
        }
    }

    private func open() {
        state.openedNotice = notice
    }
}
