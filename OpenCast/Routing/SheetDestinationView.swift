import SwiftUI

struct SheetDestinationView: View {
    @Environment(OpenCastAppModel.self) private var appModel

    let destination: SheetDestination
    let onDismiss: () -> Void
    var onChooseOrganizerShow: (String) -> Void = { _ in }

    var body: some View {
        // A sheet inherits its presenter's environment but is never beneath
        // the tab accessory, so its scroll views take no clearance for it.
        content
            .environment(nil as TabAccessoryGeometryStore?)
    }

    @ViewBuilder
    private var content: some View {
        switch destination {
        case .addByFeedURL(let onGoToShow):
            AddByFeedURLSheet(
                directoryService: appModel.podcastDirectoryService,
                resolver: appModel.podcastDirectoryResolver,
                knownPodcasts: appModel.knownPodcasts,
                onClose: onDismiss,
                onGoToShow: onGoToShow
            )
        case .addToPlaylist(let episodeID):
            AddToPlaylistSheet(episodeID: episodeID)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .analysisKeyRequired(let request):
            AnalysisKeyRequiredView(request: request)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .episodeDiagnostics(let episodeID):
            EpisodeDiagnosticsSheet(episodeID: episodeID)
        case .helpTopic(let id):
            HelpTopicSheet(topicID: id)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .importOPMLFile(let url):
            OPMLFileImportView(url: url)
        case .libraryOrder(let shows):
            LibraryOrderSheet(shows: shows)
        case .notice(let notice, let onAct, let onDismissNotice):
            NoticeDetailSheet(notice: notice, onAct: onAct, onDismissNotice: onDismissNotice)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .nukeConfirmation:
            NukeConfirmationSheet()
        case .onboarding:
            OnboardingView(
                directoryService: appModel.podcastDirectoryService,
                directoryResolver: appModel.podcastDirectoryResolver,
                knownPodcasts: appModel.knownPodcasts,
                onCompleted: onDismiss
            )
        case .playlistBuilder(let onOpenPlaylist, let onOpenSettings):
            PlaylistBuilderSheet(onOpenPlaylist: onOpenPlaylist, onOpenSettings: onOpenSettings)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .playlistOrganizer(let podcastID):
            PlaylistOrganizerSheet(podcastID: podcastID)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .podcastPreview(let request, let presenter):
            PodcastPreviewSheet(
                request: request,
                directoryService: appModel.podcastDirectoryService,
                resolver: appModel.podcastDirectoryResolver,
                knownPodcasts: appModel.knownPodcasts,
                presenter: presenter,
                onClose: onDismiss
            )
        case .podcastPlaybackSettings(let feedURL):
            PodcastPlaybackSettingsView(feedURL: feedURL)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .podcastDownloadSettings(let feedURL):
            PodcastDownloadSettingsSheet(feedURL: feedURL)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .transcriptRecap(let episodeID, let kind, let playhead):
            TranscriptRecapSheet(episodeID: episodeID, kind: kind, playhead: playhead)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .transcriptAsk(let episodeID):
            TranscriptAskSheet(episodeID: episodeID)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .upNext:
            UpNextQueueView()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .playlistOrganizerShowPicker:
            PlaylistOrganizerShowPickerSheet(onChoose: onChooseOrganizerShow)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}
