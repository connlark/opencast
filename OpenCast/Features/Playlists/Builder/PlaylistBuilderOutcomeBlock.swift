import SwiftUI

struct PlaylistBuilderOutcomeBlock: View {
    @ScaledMetric(relativeTo: .subheadline) private var glyphWidth = 22.0

    let outcome: PlaylistBuilderSectionOutcome

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            glyph
                .frame(width: glyphWidth)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(outcome.title)
                    .font(.headline)

                Text(outcome.cause)
                    .font(.subheadline)

                if let nextStep = outcome.nextStep {
                    Text(nextStep)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("Playlist Builder Outcome")
    }

    @ViewBuilder
    private var glyph: some View {
        switch outcome.glyph {
        case .fault:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .modelWords:
            Image(systemName: "wand.and.sparkles")
                .foregroundStyle(.secondary)
        }
    }
}
