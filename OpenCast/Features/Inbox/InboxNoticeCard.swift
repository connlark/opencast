import SwiftData
import SwiftUI

struct InboxNoticeCard: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.modelContext) private var modelContext

    let notice: Notice
    @Bindable var state: InboxNoticeSceneState

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            InboxNoticeButton(notice: notice, state: state, showsChevron: false)
            Button(action: dismiss) {
                Label("Dismiss", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .font(.footnote)
                    .bold()
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(InboxNoticeButtonStyle(isPressed: $state.isPressed, pressedOpacity: 0.75))
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .padding(.vertical, 8)
        .background {
            if state.showsArrivalTint, !reduceMotion {
                InboxNoticeArrivalTint(tint: notice.kind.tint, state: state)
                    .clipShape(.rect(cornerRadius: 26))
            }
        }
        .background(.fill.tertiary, in: .rect(cornerRadius: 26))
        .padding(.vertical, 8)
        .id("inbox-notice-\(notice.id)")
    }

    private func dismiss() {
        appModel.notices.dismiss(modelContext: modelContext)
    }
}
