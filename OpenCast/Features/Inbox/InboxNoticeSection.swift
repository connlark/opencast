import SwiftData
import SwiftUI

struct InboxNoticeSection: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.modelContext) private var modelContext

    let notice: Notice
    let state: InboxNoticeSceneState

    var body: some View {
        Section {
            InboxNoticeButton(notice: notice, state: state)
                .id("inbox-notice-\(notice.id)")
                .swipeActions(edge: .trailing) {
                    Button("Dismiss", systemImage: "xmark", action: dismiss)
                        .tint(.indigo)
                } onPresentationChanged: { isPresented in
                    state.isDismissShowing = isPresented
                }
                // A full swipe removes the row without reporting that Dismiss went away.
                .onDisappear {
                    state.isDismissShowing = false
                }
                .listRowBackground(arrivalBackground)
        }
    }

    /// Nil, the list's own background, once the tint has faded.
    private var arrivalBackground: (some View)? {
        state.showsArrivalTint && !reduceMotion
            ? Color(uiColor: .secondarySystemGroupedBackground).overlay {
                InboxNoticeArrivalTint(tint: notice.kind.tint, state: state)
            }
            : nil
    }

    private func dismiss() {
        appModel.notices.dismiss(modelContext: modelContext)
    }
}
