import OpenCastAnalysis

nonisolated struct PlaylistBuilderStepCall: Equatable, Sendable {
    let tool: PlaylistBuilderTool
    var search: String?
    /// `nil` for every show.
    var showTitles: [String]?
    var state: PlaylistBuilderListeningState?
    var publishedAfter: PlaylistBuilderDay?
    var publishedBefore: PlaylistBuilderDay?
    var minimumMinutes: Int?
    var maximumMinutes: Int?
    var isLaterPage = false
    var draftName: String?
}
