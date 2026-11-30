import Foundation

struct PlaylistBuilderSessionDependencies {
    var isEnabled: Bool
    var library: LibraryStore
    var playlists: PlaylistStore
    var policy: AnalysisPolicySnapshotStore
    var keys: AnalysisProviderKeyStore
    var selection: AnalysisProviderSelectionStore
    var routes: AnalysisRouteResolver
    var transports: AnalysisTransportFactory
    var usage: AnalysisUsageStore
    var consent: PlaylistBuilderConsentStore
    var downloadRecords: () -> [EpisodeDownloadRecord]
    var writeSummary: (PlaylistBuilderRunSummary) -> Void
    var now: () -> Date
}
