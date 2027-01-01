import SwiftUI

struct SettingsExternalLinkRow: View {
    let title: String
    var systemImage: String?
    let destination: URL

    var body: some View {
        Link(destination: destination) {
            LabeledContent {
                Image(systemName: "arrow.up.forward")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            } label: {
                Group {
                    if let systemImage {
                        Label(title, systemImage: systemImage)
                    } else {
                        Text(title)
                    }
                }
                .foregroundStyle(Color.primary)
            }
        }
        .accessibilityIdentifier("Settings Row \(title)")
    }
}
