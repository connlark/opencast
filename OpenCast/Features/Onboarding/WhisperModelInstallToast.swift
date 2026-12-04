import SwiftUI

struct WhisperModelInstallToast: View {
    static let title = "Tiny Whisper install started"
    static let detail = "Downloading in the background."
    static let accessibilityAnnouncement = "Tiny Whisper model install started. Downloading in the background."

    var body: some View {
        TranscriptionModelToastLabel(
            title: Self.title,
            detail: Self.detail,
            systemImage: "sparkles",
            glyphColor: .yellow
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityAnnouncement)
        .accessibilityIdentifier("Tiny Whisper Install Toast")
    }
}
