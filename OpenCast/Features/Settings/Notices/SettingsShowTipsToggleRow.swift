import SwiftData
import SwiftUI

struct SettingsShowTipsToggleRow: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        Toggle(isOn: showsTipsBinding) {
            Label {
                Text("Show Tips")
            } icon: {
                Image(systemName: "lightbulb")
                    .foregroundStyle(Color.primary)
            }
        }

        if let message = appModel.notices.lastErrorMessage {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.orange)
        }
    }

    private var showsTipsBinding: Binding<Bool> {
        Binding {
            appModel.notices.showsTips
        } set: { showsTips in
            appModel.notices.setShowsTips(showsTips, modelContext: modelContext)
        }
    }
}
