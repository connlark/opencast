import OpenCastAnalysis
import SwiftUI

struct PlaylistBuilderLiveRow: View {
    let runningStep: PlaylistBuilderStep?
    let today: PlaylistBuilderDay?
    let activity: PlaylistBuilderSession.Activity
    let waitingSince: Date?
    let modelLabel: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PlaylistBuilderStepGlyph(kind: .running)

            Text(words)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)

            if runningStep == nil {
                elapsed
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityWords)
        .accessibilityValue(runningStep == nil ? elapsed : Text(PlaylistBuilderCopy.stepInProgressValue))
        .accessibilityIdentifier(runningStep.map { "playlist-builder-step-\($0.id)" } ?? "")
    }

    private var words: String {
        if let runningStep {
            PlaylistBuilderStepWording.line(for: runningStep, today: today)
        } else if activity == .checkingKey {
            PlaylistBuilderCopy.checkingGoogleKey
        } else {
            PlaylistBuilderCopy.waiting(for: modelLabel)
        }
    }

    private var accessibilityWords: String {
        runningStep == nil && activity != .checkingKey
            ? PlaylistBuilderCopy.waitingAccessibilityLabel(for: modelLabel)
            : words
    }

    private var elapsed: Text {
        Text(timerInterval: (waitingSince ?? .now)...Date.distantFuture, countsDown: false)
    }
}
