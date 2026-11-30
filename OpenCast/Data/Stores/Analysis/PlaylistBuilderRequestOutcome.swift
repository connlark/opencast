import OpenCastAnalysis

nonisolated struct PlaylistBuilderRequestOutcome: Sendable, Equatable {
    var outcome: PlaylistBuilderOutcome
    var limit: PlaylistBuilderLimit?
    var sends: Int
    var toolCalls: [PlaylistBuilderTool: Int]
    var draftsStanding: Int
}
