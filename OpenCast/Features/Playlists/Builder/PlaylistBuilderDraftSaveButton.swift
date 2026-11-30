import SwiftUI

struct PlaylistBuilderDraftSaveButton: View {
    let title: String
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(title, systemImage: "checkmark", role: .confirm, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .disabled(!isEnabled)
            .accessibilityIdentifier("Playlist Builder Save")
    }
}
