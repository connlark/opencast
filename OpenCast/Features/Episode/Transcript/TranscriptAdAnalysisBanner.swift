import SwiftUI

struct TranscriptAdAnalysisBanner: View {
    let state: EpisodeAdAnalysisJobState

    var body: some View {
        switch state {
        case .running:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Detecting Ads")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        case .failed(let record, let isStale):
            VStack(alignment: .leading, spacing: 2) {
                Label(
                    isStale ? EpisodeAdFreePassPresentation.outdated.statusText : "Ad Detection Failed",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                if let message = record.failureKind?.passUsesCardCopy == true
                    ? EpisodePipelineState.analysisFailedMessage(for: record.failureKind) : record.errorMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(record.failureKind?.passUsesCardCopy == true ? nil : 2)
                }
            }
            .padding(.vertical, 4)
        case .completed(_, isStale: true):
            Label(EpisodeAdFreePassPresentation.outdated.statusText, systemImage: "megaphone")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
        case .unavailable, .ready, .completed:
            EmptyView()
        }
    }
}
