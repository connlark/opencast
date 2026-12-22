import SwiftData
import SwiftUI

/// A view of its own, so what it reads never re-runs the Inbox body.
struct InboxNoticeTrigger: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.isInboxRootFrontmost) private var isInboxRootFrontmost
    @Environment(\.isLaunchRefreshFinished) private var isLaunchRefreshFinished
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    let isListingInbox: Bool

    var body: some View {
        let isQuiet = isQuiet

        Color.clear
            .frame(width: 0, height: 0)
            .task(id: isQuiet) {
                guard isQuiet else {
                    return
                }
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                await appModel.evaluateNotices(modelContext: modelContext)
            }
    }

    private var isQuiet: Bool {
        isListingInbox
            && isInboxRootFrontmost
            && scenePhase == .active
            && isLaunchRefreshFinished
            && appModel.notices.current == nil
            && appModel.onboardingState.isCompleted
            && !appModel.isNowPlayingPresented
            && !appModel.parakeetPreparer.isToastPresented
            && appModel.analysisKeyRequired.request == nil
            && appModel.library.state == .idle
    }
}
