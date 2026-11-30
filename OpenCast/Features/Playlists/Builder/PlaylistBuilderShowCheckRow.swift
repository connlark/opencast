import SwiftUI

struct PlaylistBuilderShowCheckRow: View {
    @Environment(OpenCastAppModel.self) private var appModel

    let podcastID: String
    let title: String
    let unplayedCount: Int?
    let isChecked: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 12) {
                cover

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(Color.primary)
                    if let unplayedCount {
                        Text(PlaylistBuilderCopy.unplayedCount(unplayedCount))
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                    }
                }
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(isChecked ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary))
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .accessibilityAddTraits(isChecked ? .isSelected : [])
        .accessibilityIdentifier("playlist-builder-show-\(podcastID)")
    }

    private var cover: some View {
        let library = appModel.library
        let podcastCache = library.podcastCache(for: podcastID)
        return ArtworkPlaceholder(
            title: title,
            imageURL: podcastCache?.artworkURL ?? library.subscriptions.first { $0.feedURL == podcastID }?.artworkURL,
            size: 40,
            preview: podcastCache.flatMap { library.artworkPreview(for: $0) }
        )
        .clipShape(.rect(cornerRadius: 8))
        .accessibilityHidden(true)
    }
}
