import SwiftUI

struct PlaylistBuilderManualDraftSection: View {
    @Environment(OpenCastAppModel.self) private var appModel

    let session: PlaylistBuilderSession
    let draft: PlaylistBuilderSessionDraft
    @Binding var editingDraftID: PlaylistBuilderSessionDraft.ID?
    let onSave: (() -> Void)?

    var body: some View {
        let episodes = self.episodes

        Section {
            header(episodes: episodes)
                .padding(.vertical, 6)
                .modifier(PlaylistBuilderDraftDimming(isDimmed: !isIdle))

            ForEach(rows(episodes)) { row in
                PlaylistBuilderDraftEpisodeRow(episode: row.value)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("playlist-builder-draft-\(draft.id)-episode-\(row.value.episodeID)")
                    .modifier(
                        PlaylistRowActionsModifier {
                            removeEpisodes(withIDs: [row.value.episodeID])
                        }
                    )
                    .modifier(PlaylistBuilderDraftDimming(isDimmed: !isIdle))
            }
            .onMove(perform: moveAction)
            .onDelete(perform: deleteAction)
        }
    }

    private func header(episodes: [EpisodeListItemSnapshot]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                PlaylistArtworkMosaic(sources: coverSources(episodes), cornerRadius: 10)
                    .frame(width: 64, height: 64)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 8) {
                        PlaylistBuilderDraftName(name: draft.name, isCentered: false, onRename: rename)
                            .font(.title3)
                            .bold()

                        if onSave != nil {
                            PlaylistBuilderDraftSaveButton(
                                title: PlaylistBuilderCopy.savePlaylist,
                                isEnabled: session.canSave(draft.id) && isIdle,
                                action: save
                            )
                        }
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            summary(episodes)
                            Spacer(minLength: 8)
                            editControls(canEdit: !episodes.isEmpty)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            summary(episodes)
                            editControls(canEdit: !episodes.isEmpty)
                        }
                    }
                }
            }

            if !draft.note.isEmpty {
                Text(draft.note)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if draft.lostListenerEdits, let modelLabel = session.modelLabel {
                PlaylistBuilderDraftNotice(text: PlaylistBuilderCopy.lostListenerEdits(modelLabel))
            }
            if draft.lostUnfollowedShows {
                PlaylistBuilderDraftNotice(text: PlaylistBuilderCopy.lostUnfollowedShows)
            }
        }
    }

    private func summary(_ episodes: [EpisodeListItemSnapshot]) -> some View {
        let totalDuration: TimeInterval = episodes.reduce(0) { $0 + ($1.duration ?? 0) }
        return PlaylistSummaryText(itemCount: episodes.count, totalDuration: totalDuration)
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private func editControls(canEdit: Bool) -> some View {
        GlassEffectContainer {
            HStack(spacing: 8) {
                if isEditing {
                    Menu(PlaylistOrganizerCopy.sortEpisodes, systemImage: "arrow.up.arrow.down") {
                        Button(PlaylistItemSortOrder.oldestFirst.title, action: sortOldestFirst)
                        Button(PlaylistItemSortOrder.newestFirst.title, action: sortNewestFirst)
                    }
                    .menuStyle(.button)
                    .labelStyle(.iconOnly)
                }

                Button(isEditing ? PlaylistBuilderCopy.done : PlaylistBuilderCopy.edit, action: toggleEditing)
                    .disabled(!canEdit && !isEditing)
            }
            .font(.subheadline)
            .buttonStyle(.glass)
        }
    }

    private var episodes: [EpisodeListItemSnapshot] {
        guard case .manual(let episodes) = draft.content else {
            return []
        }
        return episodes
    }

    private func rows(_ episodes: [EpisodeListItemSnapshot]) -> [PlaylistBuilderDraftRow<EpisodeListItemSnapshot>] {
        episodes.map { PlaylistBuilderDraftRow(id: "\(draft.id)-\($0.episodeID)", value: $0) }
    }

    private func coverSources(_ episodes: [EpisodeListItemSnapshot]) -> PlaylistCoverSources {
        var podcastIDs = Set<String>()
        var artworkURLs: [URL] = []
        for episode in episodes {
            guard artworkURLs.count < PlaylistCoverSources.maximumArtworkCount else {
                break
            }
            guard podcastIDs.insert(episode.podcastID).inserted else {
                continue
            }
            let artwork = appModel.library.podcastCache(for: episode.podcastID)?.artworkURL ?? episode.artworkURL
            if let url = artwork.flatMap(URL.init(string:)) {
                artworkURLs.append(url)
            }
        }
        return PlaylistCoverSources(artworkURLs: artworkURLs, fallbackTitle: draft.name)
    }

    private var isIdle: Bool {
        session.activity == .idle
    }

    private var isEditing: Bool {
        editingDraftID == draft.id
    }

    private var moveAction: ((IndexSet, Int) -> Void)? {
        guard isEditing else {
            return nil
        }
        return moveEpisodes
    }

    private var deleteAction: ((IndexSet) -> Void)? {
        guard isEditing else {
            return nil
        }
        return deleteEpisodes
    }

    private func toggleEditing() {
        editingDraftID = isEditing ? nil : draft.id
    }

    private func rename(_ name: String) {
        guard isIdle else {
            return
        }
        session.rename(draft.id, to: name)
    }

    private func removeEpisodes(withIDs episodeIDs: Set<String>) {
        guard isIdle else {
            return
        }
        session.removeEpisodes(episodeIDs, from: draft.id)
    }

    private func deleteEpisodes(atOffsets offsets: IndexSet) {
        let episodes = self.episodes
        let episodeIDs = offsets.compactMap { episodes.indices.contains($0) ? episodes[$0].episodeID : nil }
        removeEpisodes(withIDs: Set(episodeIDs))
    }

    private func moveEpisodes(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard isIdle else {
            return
        }
        session.moveEpisodes(in: draft.id, from: source, to: destination)
    }

    private func sortOldestFirst() {
        sort(by: .oldestFirst)
    }

    private func sortNewestFirst() {
        sort(by: .newestFirst)
    }

    private func sort(by order: PlaylistItemSortOrder) {
        guard isIdle else {
            return
        }
        session.sortEpisodes(in: draft.id, by: order)
    }

    private func save() {
        onSave?()
    }
}
