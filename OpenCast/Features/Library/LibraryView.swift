import SwiftData
import SwiftUI

struct LibraryView: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(SceneLibraryLayouts.self) private var sceneLibraryLayouts: SceneLibraryLayouts?
    @State private var sampleSubscriptionErrorMessage: String?
    @State private var isSubscribingSample = false
    @State private var namePromptRequest: PlaylistNamePromptRequest?
    @State private var pendingOpenPlaylistID: String?
    @State private var notesCount: Int?
    @State private var isChoosingOPMLFile = false
    @State private var opmlFileErrorMessage: String?
    @State private var sheetDestination: SheetDestination?

    let onSearchForPodcasts: () -> Void
    let onAddByFeedURL: () -> Void
    let onImportOPMLFile: (URL) -> Void
    let onOpenPlaylists: () -> Void
    let onOpenUpNext: () -> Void
    let onOpenPlaylist: (String) -> Void
    let onOpenNotes: () -> Void
    /// Nil while the Settings tab is on the bar: no button.
    let onOpenSettings: (() -> Void)?

    private var displaySettings: LibraryDisplaySettingsStore {
        appModel.libraryDisplaySettings
    }

    private var layout: LibraryLayout {
        let preference = displaySettings.layout
        let isRegularWidth = horizontalSizeClass == .regular
        return sceneLibraryLayouts?.layout(of: .library, for: preference, isRegularWidth: isRegularWidth)
            ?? preference.resolved(isRegularWidth: isRegularWidth)
    }

    var body: some View {
        let subscriptions = displaySettings.orderedSubscriptions(in: appModel.library)

        content(subscriptions: subscriptions)
            .animation(reduceMotion ? nil : .default, value: appModel.library.state)
            .animation(reduceMotion ? nil : .default, value: subscriptions.map(\.feedURL))
            .animation(reduceMotion ? nil : .default, value: layout)
            .animation(reduceMotion ? nil : .default, value: appModel.library.lastRefreshWasOffline)
            .safeAreaInset(edge: .top, spacing: 0) {
                SettingsErrorBanner(message: displaySettings.lastErrorMessage)
            }
            .navigationTitle("Library")
            .toolbarMinimizationBehavior(.onScrollDown, for: .navigationBar)
            .refreshable {
                await appModel.library.refreshAll(modelContext: modelContext)
            }
            .toolbar {
                if let onOpenSettings {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Settings", systemImage: "gearshape", action: onOpenSettings)
                    }
                }

                if !subscriptions.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        LibraryViewOptionsMenu(resolvedLayout: layout, onReorder: reorderShows)
                    }
                    .visibilityPriority(.low)
                }

                ToolbarItem(placement: .topBarPinnedTrailing) {
                    Menu {
                        Button("Search for Podcasts", systemImage: "magnifyingglass", action: onSearchForPodcasts)
                            .accessibilityIdentifier("Search for Podcasts")
                        Button("Add by Feed URL…", systemImage: "dot.radiowaves.up.forward", action: onAddByFeedURL)
                            .accessibilityIdentifier("Add by Feed URL")
                        Button("Import OPML File…", systemImage: "square.and.arrow.down", action: chooseOPMLFile)
                            .accessibilityIdentifier("Import OPML File")
                        Divider()
                        Button("New Playlist…", systemImage: "text.badge.plus", action: promptNewPlaylist)
                            .accessibilityIdentifier("New Playlist")
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                }
            }
            .playlistNamePrompt($namePromptRequest, onCommit: createPlaylist)
            .sheet(item: $sheetDestination) { destination in
                SheetDestinationView(destination: destination, onDismiss: { sheetDestination = nil })
            }
            .fileImporter(
                isPresented: $isChoosingOPMLFile,
                allowedContentTypes: OPMLFileDocument.readableContentTypes,
                allowsMultipleSelection: false,
                onCompletion: importOPMLFile
            )
            .alert("Couldn’t Open the File", item: $opmlFileErrorMessage) { _ in
            } message: { message in
                Text(message)
            }
            .onChange(of: namePromptRequest) {
                openPendingPlaylistAfterPrompt()
            }
            .onChange(of: pendingOpenPlaylistID) {
                openPendingPlaylistAfterPrompt()
            }
            .onChange(of: displaySettings.layout, initial: true) { _, preference in
                sceneLibraryLayouts?.observe(preference, on: .library, isRegularWidth: horizontalSizeClass == .regular)
            }
            .onAppear(perform: appModel.library.advanceNewEpisodeReferenceDate)
            .onChange(of: scenePhase) { _, scenePhase in
                if scenePhase == .active {
                    appModel.library.advanceNewEpisodeReferenceDate()
                }
            }
            .task(id: notesCountKey) {
                loadNotesCount()
            }
    }

    private func reorderShows() {
        let shows = displaySettings.subscriptionsForManualOrdering(in: appModel.library)
        sheetDestination = .libraryOrder(shows.map(LibraryOrderShow.init))
    }

    @ViewBuilder
    private func content(subscriptions: [SubscriptionRecord]) -> some View {
        switch appModel.library.state {
        case .loading where subscriptions.isEmpty:
            List {
                ProgressView()
            }
        default:
            if subscriptions.isEmpty {
                List {
                    if hasCollections {
                        collectionsSection(notesCount: notesCount == 0 ? nil : notesCount)
                    }

                    if case .failed(let message) = appModel.library.state {
                        LibraryUnavailableView(title: "Library Unavailable", message: message)
                    } else {
                        LibraryEmptyStateView(
                            syncActivity: appModel.syncStatus.libraryActivity,
                            isSubscribingSample: isSubscribingSample,
                            sampleSubscriptionErrorMessage: sampleSubscriptionErrorMessage,
                            onSearchForPodcasts: onSearchForPodcasts,
                            onSubscribeSample: subscribeToSample
                        )
                    }
                }
            } else if layout == .grid {
                LibrarySubscriptionGridView(
                    subscriptions: subscriptions,
                    showsNewEpisodeCount: displaySettings.showsNewEpisodeBadges
                ) {
                    loadFailure
                    if appModel.library.lastRefreshWasOffline {
                        LibraryOfflineNotice()
                    }
                    collectionsHeader(notesCount: notesCount)
                        .padding(.vertical, 4)
                }
                .transition(.opacity)
            } else {
                List {
                    loadFailure
                    offlineNoticeSection

                    collectionsSection(notesCount: notesCount)

                    Section {
                        ForEach(subscriptions) { subscription in
                            LibrarySubscriptionRowView(
                                subscription: subscription,
                                showsNewEpisodeCount: displaySettings.showsNewEpisodeBadges
                            )
                        }
                    }
                }
                .listSectionSpacing(12)
                .accessibilityIdentifier("Library List")
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private var loadFailure: some View {
        if let failure = appModel.library.initialLoadFailure {
            LibraryUnavailableView(title: "Library Unavailable", message: failure)
        }
    }

    @ViewBuilder
    private var offlineNoticeSection: some View {
        if appModel.library.lastRefreshWasOffline {
            Section {
                LibraryOfflineNotice()
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
    }

    private var hasCollections: Bool {
        !appModel.playlists.playlists.isEmpty || !appModel.upNextQueue.items.isEmpty || (notesCount ?? 0) > 0
    }

    private func collectionsSection(notesCount: Int?) -> some View {
        Section {
            collectionsHeader(notesCount: notesCount)
                .listRowInsets(.vertical, 0)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
        }
    }

    private func collectionsHeader(notesCount: Int?) -> some View {
        LibraryCollectionsHeader(
            playlistCount: appModel.playlists.playlists.count,
            upNextCount: appModel.upNextQueue.items.count,
            notesCount: notesCount,
            onOpenPlaylists: onOpenPlaylists,
            onOpenUpNext: onOpenUpNext,
            onOpenNotes: onOpenNotes
        )
    }

    /// With Show Note Button off this reads no notes revision, so note
    /// changes never reach the Library and nothing is counted.
    private var notesCountKey: LibraryNotesCountKey {
        let isEnabled = appModel.playbackSettings.showsPrivateNoteButtons
        return LibraryNotesCountKey(
            isEnabled: isEnabled,
            revision: isEnabled ? appModel.episodeNotes.allNotesRevision : 0
        )
    }

    private func loadNotesCount() {
        guard appModel.playbackSettings.showsPrivateNoteButtons else {
            notesCount = nil
            return
        }
        // A count that fails to load still shows the row, without a number.
        notesCount = (try? EpisodeNoteStore.noteCount(in: modelContext)) ?? 0
    }

    private func chooseOPMLFile() {
        isChoosingOPMLFile = true
    }

    private func importOPMLFile(_ result: Result<[URL], any Error>) {
        switch result {
        case .success(let urls):
            if let url = urls.first {
                onImportOPMLFile(url)
            }
        case .failure(let error):
            opmlFileErrorMessage = error.localizedDescription
        }
    }

    private func promptNewPlaylist() {
        namePromptRequest = .create()
    }

    private func createPlaylist(_ request: PlaylistNamePromptRequest, name: String) {
        let summary = appModel.performPlaylistMutation {
            appModel.playlists.create(name: name, kind: .manual, modelContext: modelContext)
        }
        pendingOpenPlaylistID = summary?.playlistID
    }

    /// Pushing from the alert's own action would race its dismissal, so the
    /// new playlist opens once the prompt's request has cleared. Both orders
    /// of the two state changes end here.
    private func openPendingPlaylistAfterPrompt() {
        guard namePromptRequest == nil, let playlistID = pendingOpenPlaylistID else {
            return
        }
        pendingOpenPlaylistID = nil
        onOpenPlaylist(playlistID)
    }

    private func subscribeToSample() {
        guard !isSubscribingSample else {
            return
        }

        Task {
            await performSampleSubscription()
        }
    }

    private func performSampleSubscription() async {
        sampleSubscriptionErrorMessage = nil
        isSubscribingSample = true
        defer {
            isSubscribingSample = false
        }

        do {
            try await appModel.library.subscribe(
                to: OpenCastConstants.thisAmericanLifeFeedURL,
                modelContext: modelContext
            )
        } catch is CancellationError {
        } catch {
            sampleSubscriptionErrorMessage = error.localizedDescription
        }
    }
}
