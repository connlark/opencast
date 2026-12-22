import SwiftData
import SwiftUI

struct InboxNoticeBehavior: ViewModifier {
    private struct Status: Equatable {
        let noticeID: String?
        let isOnScreen: Bool
        let isHeld: Bool
    }

    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitchControlRunning
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning
    @Environment(\.isInboxRootFrontmost) private var isInboxRootFrontmost
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    @Bindable var state: InboxNoticeSceneState

    func body(content: Content) -> some View {
        let status = status

        content
            .onChange(of: status) { old, status in
                if status.noticeID != old.noticeID {
                    noticeDidChange(to: status.noticeID)
                }
                report(status)
            }
            .onAppear {
                report(status)
            }
            .onDisappear {
                appModel.notices.removeScene(state.id)
            }
            .sheet(item: $state.openedNotice, onDismiss: runPendingChoice) { notice in
                SheetDestinationView(
                    destination: .notice(
                        notice,
                        onAct: { close(choosing: .act(ruleID: notice.id)) },
                        onDismissNotice: { close(choosing: .dismiss) }
                    ),
                    onDismiss: { state.openedNotice = nil }
                )
            }
    }

    private var status: Status {
        guard let notice = appModel.notices.current else {
            return Status(noticeID: nil, isOnScreen: false, isHeld: false)
        }
        let isActive = scenePhase == .active
        let isOnScreen = isActive
            && isInboxRootFrontmost
            && !appModel.isNowPlayingPresented
            && !state.visibleRowIDs.isEmpty
        let isTouched = state.isPressed
            || state.isDismissShowing
            || state.isGridScrolling
            || state.openedNotice != nil
            || state.pendingChoice != nil
        // The listener's touch holds while this window is active, whether or not its row counts as on screen.
        let isHeld = (isActive && isTouched)
            || (isOnScreen && (isVoiceOverRunning || isSwitchControlRunning))
        return Status(noticeID: notice.id, isOnScreen: isOnScreen, isHeld: isHeld)
    }

    private func noticeDidChange(to noticeID: String?) {
        if noticeID == nil {
            state.openedNotice = nil
            state.isDismissShowing = false
        } else {
            state.showsArrivalTint = true
        }
    }

    private func report(_ status: Status) {
        guard let notice = appModel.notices.current else {
            return
        }
        let isNewShowing = status.isOnScreen && !appModel.notices.isShowingCounted
        appModel.notices.update(
            scene: state.id,
            isOnScreen: status.isOnScreen,
            isHeld: status.isHeld,
            modelContext: modelContext
        )
        if isNewShowing {
            AccessibilityNotification.Announcement(
                "\(notice.kind.label) from opencast: \(notice.title). At the top of the Inbox."
            ).post()
        }
    }

    private func close(choosing choice: InboxNoticeSceneState.Choice) {
        state.pendingChoice = choice
        state.openedNotice = nil
    }

    /// Acting from the sheet's own button would race its dismissal.
    private func runPendingChoice() {
        let choice = state.pendingChoice
        state.pendingChoice = nil
        switch choice {
        case .act(let ruleID):
            appModel.actOnNotice(ruleID: ruleID, modelContext: modelContext)
        case .dismiss:
            appModel.notices.dismiss(modelContext: modelContext)
        case nil:
            break
        }
    }
}
