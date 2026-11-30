nonisolated struct PlaylistBuilderStep: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case note(String)
        case tool(PlaylistBuilderStepCall)
    }

    enum State: Equatable, Sendable {
        case running
        case finished(rows: Int?, total: Int?)
        case refused
    }

    let id: Int
    var kind: Kind
    var state: State
}
