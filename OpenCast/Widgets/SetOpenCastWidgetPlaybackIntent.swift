import AppIntents

struct SetOpenCastWidgetPlaybackIntent: AudioPlaybackIntent {
    nonisolated static let title: LocalizedStringResource = "Play or Pause"
    nonisolated static var supportedModes: IntentModes { .background }
    nonisolated static var allowedExecutionTargets: IntentExecutionTargets { .main }
    nonisolated static var isDiscoverable: Bool { false }
    @Parameter(title: "Episode") var episodeID: String
    @Parameter(title: "Playing") var isPlaying: Bool

    nonisolated init() {}

    nonisolated init(episodeID: String, isPlaying: Bool) {
        self.episodeID = episodeID
        self.isPlaying = isPlaying
    }

    func perform() async throws -> some IntentResult {
        // The system runs an audio playback intent in the app's process, never in the widget's.
        #if !OPENCAST_WIDGET_EXTENSION
        try await OpenCastIntentAccess.setWidgetPlayback(episodeID: episodeID, isPlaying: isPlaying)
        #endif
        return .result()
    }
}
