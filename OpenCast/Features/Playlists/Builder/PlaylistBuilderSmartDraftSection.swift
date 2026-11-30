import SwiftUI

struct PlaylistBuilderSmartDraftSection: View {
    private static let matchingNowLimit = 10
    private static let saveButtonClearance = 52.0

    @Environment(OpenCastAppModel.self) private var appModel
    @State private var unplayedCounts: [String: Int] = [:]
    @State private var matchingNow: PlaylistBuilderRulePreview?
    @State private var refreshedRevision: Int?

    let session: PlaylistBuilderSession
    let draft: PlaylistBuilderSessionDraft
    let namedShowIDs: [String]
    let onSave: (() -> Void)?

    var body: some View {
        let savable = savableRule(of: draft)
        let titles = showTitles
        let checked = checkedShowIDs(of: draft)
        let showRows = namedShowIDs
            .filter { titles[$0] != nil }
            .map { PlaylistBuilderDraftRow(id: "\(draft.id)-show-\($0)", value: $0) }
        let revision = libraryRevision

        Section {
            hero(savable: savable, titles: titles)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .modifier(PlaylistBuilderDraftDimming(isDimmed: !isIdle))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .onChange(of: revision, initial: true, refreshIfLibraryChanged)
        }

        if !showRows.isEmpty {
            Section {
                ForEach(showRows) { row in
                    PlaylistBuilderShowCheckRow(
                        podcastID: row.value,
                        title: titles[row.value] ?? "",
                        unplayedCount: unplayedCounts[row.value],
                        isChecked: checked.contains(row.value),
                        onToggle: { toggleShow(row.value) }
                    )
                    .modifier(PlaylistBuilderDraftDimming(isDimmed: !isIdle))
                }
            } header: {
                Text(PlaylistBuilderCopy.showsHeader)
                    .textCase(nil)
                    .onChange(of: revision, initial: true, refreshIfLibraryChanged)
            }
        }

        if savable != nil, let matchingNow {
            Section {
                ForEach(matchingRows(matchingNow)) { row in
                    PlaylistBuilderMatchingEpisodeRow(episode: row.value)
                        .accessibilityElement(children: .combine)
                        .modifier(PlaylistBuilderDraftDimming(isDimmed: !isIdle))
                }
            } header: {
                HStack {
                    Text(PlaylistBuilderCopy.matchingNowHeader)
                    Spacer()
                    Text(PlaylistBuilderCopy.episodeCount(matchingNow.total))
                }
                .textCase(nil)
                .onChange(of: revision, initial: true, refreshIfLibraryChanged)
            }
        }
    }

    private func hero(savable: PlaylistRule?, titles: [String: String]) -> some View {
        VStack(spacing: 12) {
            VStack(spacing: 5) {
                PlaylistBuilderDraftName(name: draft.name, isCentered: true, onRename: rename)
                    .font(.title2)
                    .bold()
                    .padding(.horizontal, onSave == nil ? 0 : Self.saveButtonClearance)
                    .overlay(alignment: .topTrailing) {
                        if onSave != nil {
                            PlaylistBuilderDraftSaveButton(
                                title: PlaylistBuilderCopy.saveSmartPlaylist,
                                isEnabled: session.canSave(draft.id) && isIdle,
                                action: save
                            )
                        }
                    }

                Label {
                    Text(PlaylistBuilderCopy.smartPlaylistSummary(matchesNow))
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.tint)
                }
                .font(.subheadline)
            }

            if let savable {
                VStack(spacing: 2) {
                    Text(PlaylistBuilderSmartRuleWording.sentence(for: savable, titles: titles))
                    Text(PlaylistBuilderSmartRuleWording.line(for: savable))
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 12) {
                    PlaylistBuilderDraftNotice(text: PlaylistBuilderCopy.noShowsChosen)
                    Button(PlaylistBuilderCopy.allShows, systemImage: "books.vertical", action: useEveryShow)
                        .font(.subheadline)
                        .buttonStyle(.glass)
                }
            }

            if draft.lostListenerEdits, let modelLabel = session.modelLabel {
                PlaylistBuilderDraftNotice(text: PlaylistBuilderCopy.lostListenerEdits(modelLabel))
            }
            if draft.lostUnfollowedShows {
                PlaylistBuilderDraftNotice(text: PlaylistBuilderCopy.lostUnfollowedShows)
            }
        }
    }

    private var matchesNow: Int {
        guard case .smart(_, _, let matchesNow) = draft.content else {
            return 0
        }
        return matchesNow
    }

    private var showTitles: [String: String] {
        let library = appModel.library
        var priorityPodcastIDs: [String] = []
        if case .smart(let rule, _, _) = draft.content {
            priorityPodcastIDs = rule.priorityPodcastIDs ?? []
        }
        var titles: [String: String] = [:]
        for podcastID in namedShowIDs + priorityPodcastIDs {
            titles[podcastID] = library.podcastCache(for: podcastID)?.title
                ?? library.subscriptions.first { $0.feedURL == podcastID }?.title
        }
        return titles
    }

    /// Both revisions only increase, so the sum moves whenever either does.
    private var libraryRevision: Int {
        appModel.library.episodeSearchCorpusRevision &+ appModel.library.progressChangeRevision
    }

    private var isIdle: Bool {
        session.activity == .idle
    }

    /// `draft` holds the value from before an edit until the column draws again.
    private var currentDraft: PlaylistBuilderSessionDraft {
        session.drafts.first { $0.id == draft.id } ?? draft
    }

    /// Never the draft's own rule for drawing: its empty show list reads as every show.
    private func savableRule(of draft: PlaylistBuilderSessionDraft) -> PlaylistRule? {
        guard case .smart(let rule, let namedShows, _) = draft.content else {
            return nil
        }
        return session.savableRule(rule, namedShows: namedShows)
    }

    private func checkedShowIDs(of draft: PlaylistBuilderSessionDraft) -> Set<String> {
        guard case .smart(let rule, true, _) = draft.content else {
            return []
        }
        return Set(rule.podcastIDs ?? [])
    }

    private func matchingRows(_ preview: PlaylistBuilderRulePreview) -> [PlaylistBuilderDraftRow<EpisodeListItemSnapshot>] {
        preview.episodes.map { PlaylistBuilderDraftRow(id: "\(draft.id)-matching-\($0.episodeID)", value: $0) }
    }

    private func refreshIfLibraryChanged() {
        guard libraryRevision != refreshedRevision else {
            return
        }
        refreshedRevision = libraryRevision
        refreshUnplayedCounts()
        refreshMatchingNow()
    }

    private func refreshUnplayedCounts() {
        let library = appModel.library
        var counts: [String: Int] = [:]
        for podcastID in namedShowIDs {
            counts[podcastID] = PodcastEpisodeListModel.make(
                episodes: library.episodes(forPodcastID: podcastID),
                filter: .all,
                sortOrder: .newestFirst,
                library: library,
                downloadRecords: appModel.downloads.records
            ).unplayedEpisodeCount
        }
        unplayedCounts = counts
    }

    private func refreshMatchingNow() {
        matchingNow = savableRule(of: currentDraft).map { session.preview($0, limit: Self.matchingNowLimit) }
    }

    private func toggleShow(_ podcastID: String) {
        guard isIdle else {
            return
        }
        var checked = checkedShowIDs(of: currentDraft)
        if checked.remove(podcastID) == nil {
            checked.insert(podcastID)
        }
        session.setShows(checked, in: draft.id)
        refreshMatchingNow()
    }

    private func useEveryShow() {
        guard isIdle else {
            return
        }
        session.useEveryShow(in: draft.id)
        refreshMatchingNow()
    }

    private func rename(_ name: String) {
        guard isIdle else {
            return
        }
        session.rename(draft.id, to: name)
    }

    private func save() {
        onSave?()
    }
}
