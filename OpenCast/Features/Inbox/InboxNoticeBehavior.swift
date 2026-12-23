import SwiftData
import SwiftUI

struct InboxNoticeBehavior: ViewModifier {
    private enum Choice {
        case act(Notice)
        case dismiss(Notice)
    }

    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext
    @State private var pendingChoice: Choice?

    @Binding var state: InboxNoticeSceneState

    func body(content: Content) -> some View {
        content
            .onChange(of: appModel.notices.current?.id) { _, noticeID in
                if noticeID == nil {
                    // Not reset in place: a grid card on its way out still draws from the old one.
                    state = InboxNoticeSceneState()
                }
            }
            .sheet(item: $state.openedNotice, onDismiss: runPendingChoice) { notice in
                SheetDestinationView(
                    destination: .notice(
                        notice,
                        onAct: { close(choosing: .act(notice)) },
                        onDismissNotice: { close(choosing: .dismiss(notice)) }
                    ),
                    onDismiss: { state.openedNotice = nil }
                )
            }
    }

    private func close(choosing choice: Choice) {
        pendingChoice = choice
        state.openedNotice = nil
    }

    /// Acting from the sheet's own button would race its dismissal.
    private func runPendingChoice() {
        let choice = pendingChoice
        pendingChoice = nil
        switch choice {
        case .act(let notice):
            appModel.actOnNotice(notice, modelContext: modelContext)
        case .dismiss(let notice):
            appModel.notices.retire(ruleID: notice.id, modelContext: modelContext)
        case nil:
            break
        }
    }
}
