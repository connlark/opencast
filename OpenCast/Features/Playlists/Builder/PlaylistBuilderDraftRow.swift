/// IDs scoped by draft: an iOS 27 List moves a cell between sections whose rows share an ID, and
/// the moved cell keeps its old configuration.
nonisolated struct PlaylistBuilderDraftRow<Value: Sendable>: Identifiable, Sendable {
    let id: String
    let value: Value
}
