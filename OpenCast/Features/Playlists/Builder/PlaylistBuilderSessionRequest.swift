import OpenCastAnalysis

nonisolated struct PlaylistBuilderSessionRequest: Identifiable, Equatable, Sendable {
    let id: Int
    let text: String
    let firstStepID: Int
    var ending: PlaylistBuilderSession.Ending?
    var limit: PlaylistBuilderLimit?
    var durationIssue: PlaylistBuilderDurationIssue?
    var closingText: String?
    var madeDraft = false
}
