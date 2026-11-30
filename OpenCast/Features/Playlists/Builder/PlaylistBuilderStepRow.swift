import OpenCastAnalysis
import SwiftUI

struct PlaylistBuilderStepRow: View {
    let step: PlaylistBuilderStep
    let today: PlaylistBuilderDay?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PlaylistBuilderStepGlyph(kind: isFinished ? .finished : .running)

            Text(PlaylistBuilderStepWording.line(for: step, today: today))
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isFinished ? PlaylistBuilderCopy.stepDoneValue : PlaylistBuilderCopy.stepInProgressValue)
        .accessibilityIdentifier("playlist-builder-step-\(step.id)")
    }

    private var isFinished: Bool {
        if case .finished = step.state { true } else { false }
    }
}
