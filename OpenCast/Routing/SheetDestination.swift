import Foundation

enum SheetDestination: Identifiable {
    case addByFeedURL(onGoToShow: (String) -> Void)
    case addToPlaylist(episodeID: String)
    case analysisKeyRequired(AnalysisKeyRequiredRequest)
    case episodeDiagnostics(episodeID: String)
    case helpTopic(id: String)
    case importOPMLFile(URL)
    case libraryOrder([LibraryOrderShow])
    case notice(Notice, onAct: () -> Void, onDismissNotice: () -> Void)
    case nukeConfirmation
    case onboarding
    case playlistBuilder(onOpenPlaylist: (String) -> Void, onOpenSettings: () -> Void)
    case playlistOrganizer(podcastID: String)
    case podcastPreview(PodcastPreviewRequest, PodcastPreviewPresenter)
    case podcastPlaybackSettings(feedURL: String)
    case podcastDownloadSettings(feedURL: String)
    case transcriptRecap(episodeID: String, kind: TranscriptRecapWindowKind, playhead: TimeInterval)
    case transcriptAsk(episodeID: String)
    case upNext
    /// A presenter must pass `onChooseOrganizerShow` to `SheetDestinationView`;
    /// its default no-op would leave the picker's rows silently inert.
    case playlistOrganizerShowPicker

    var id: String {
        switch self {
        case .addByFeedURL:
            "addByFeedURL"
        case .addToPlaylist(let episodeID):
            "addToPlaylist-\(episodeID)"
        case .analysisKeyRequired(let request):
            "analysisKeyRequired-\(request.id.uuidString)"
        case .episodeDiagnostics(let episodeID):
            "episodeDiagnostics-\(episodeID)"
        case .helpTopic(let id):
            "helpTopic-\(id)"
        case .importOPMLFile(let url):
            "importOPMLFile-\(url.absoluteString)"
        case .libraryOrder:
            "libraryOrder"
        case .notice(let notice, _, _):
            "notice-\(notice.id)"
        case .nukeConfirmation:
            "nukeConfirmation"
        case .onboarding:
            "onboarding"
        case .playlistBuilder:
            "playlistBuilder"
        case .playlistOrganizer(let podcastID):
            "playlistOrganizer-\(podcastID)"
        case .podcastPreview(let request, _):
            "podcastPreview-\(request.id.uuidString)"
        case .podcastPlaybackSettings(let feedURL):
            "podcastPlaybackSettings-\(feedURL)"
        case .podcastDownloadSettings(let feedURL):
            "podcastDownloadSettings-\(feedURL)"
        case .transcriptRecap(let episodeID, let kind, let playhead):
            "transcriptRecap-\(episodeID)-\(kind.rawValue)-\(Int(playhead))"
        case .transcriptAsk(let episodeID):
            "transcriptAsk-\(episodeID)"
        case .upNext:
            "upNext"
        case .playlistOrganizerShowPicker:
            "playlistOrganizerShowPicker"
        }
    }
}
