import SwiftUI

struct PlaylistBuilderStepGlyph: View {
    nonisolated enum Kind: Equatable, Sendable {
        case finished
        case running
        case warning
        case stopped
    }

    @ScaledMetric(relativeTo: .subheadline) private var side = 22.0

    let kind: Kind

    var body: some View {
        symbol
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var symbol: some View {
        switch kind {
        case .finished:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .stopped:
            Image(systemName: "stop.circle")
                .foregroundStyle(.secondary)
        }
    }
}
