import SwiftUI

struct PlaylistBuilderStepsSummaryRow: View {
    let count: Int
    let limitWarning: Bool
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .top, spacing: 12) {
                PlaylistBuilderStepGlyph(kind: limitWarning ? .warning : .finished)

                VStack(alignment: .leading, spacing: 2) {
                    if limitWarning {
                        Text(PlaylistBuilderCopy.limitWithDraft)
                            .font(.subheadline)
                    }
                    Text(PlaylistBuilderCopy.builtInSteps(count))
                        .font(limitWarning ? .footnote : .subheadline)
                        .foregroundStyle(limitWarning ? Color.secondary : Color.primary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                    .font(.footnote)
                    .bold()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("Playlist Builder Steps Summary")
    }
}
