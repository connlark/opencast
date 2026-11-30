import SwiftUI

struct PlaylistBuilderDraftEpisodeRow: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let episode: EpisodeListItemSnapshot

    var body: some View {
        HStack(spacing: 12) {
            ArtworkPlaceholder(
                title: episode.podcastTitle,
                imageURL: episode.artworkURL,
                size: 44,
                cacheKind: .episode,
                preview: appModel.library.artworkPreview(for: episode)
            )
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(episode.title)
                    .lineLimit(dynamicTypeSize >= .xxLarge ? 3 : 2)
                detail
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var detail: some View {
        let length = episode.duration.map(PlaylistDurationFormat.short)
        return ViewThatFits(in: .horizontal) {
            Text(PlaylistBuilderCopy.draftEpisodeDetail(show: episode.podcastTitle, length: length))
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 0) {
                Text(episode.podcastTitle)
                    .lineLimit(2)
                if let length {
                    Text(length)
                }
            }
        }
    }
}
