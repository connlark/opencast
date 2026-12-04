import SwiftUI

struct ParakeetPrepareToast: View {
    static let title = "Preparing the speech model"
    static let detail = "Accurate transcripts will start faster."
    static let accessibilityAnnouncement = "\(title). \(detail)"
    static let explanation = "The Accurate model has to be prepared for this device once after it is installed, and again after each opencast update. opencast does it now, while the app is open, so that your next transcript starts right away instead of waiting about half a minute."

    let onExplain: () -> Void

    var body: some View {
        Button(action: onExplain) {
            TranscriptionModelToastLabel(
                title: Self.title,
                detail: Self.detail,
                systemImage: "info.circle",
                glyphColor: .accentColor
            )
            .contentShape(.rect(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 420)
        .accessibilityLabel(Self.accessibilityAnnouncement)
        .accessibilityIdentifier("Parakeet Prepare Toast")
    }
}
