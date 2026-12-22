import SwiftUI

struct SettingsNoticesView: View {
    static let title = "Tips & Notices"

    var body: some View {
        Form {
            Section {
                SettingsShowTipsToggleRow()
            } footer: {
                Text("Tips suggest settings that fit how you listen. opencast shows at most one a day.")
            }
        }
        .settingsSubscreen(title: Self.title)
    }
}
