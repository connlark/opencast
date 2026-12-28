import SwiftUI

struct NewEpisodeOverridePicker: View {
    let title: LocalizedStringKey
    let defaultLabel: LocalizedStringKey
    @Binding var selection: Bool?

    var body: some View {
        Picker(title, selection: $selection) {
            Text(defaultLabel)
                .tag(Bool?.none)
            Divider()
            Text("On").tag(Optional(true))
            Text("Off").tag(Optional(false))
        }
    }
}
