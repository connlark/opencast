import OpenCastAnalysis

nonisolated struct PlaylistBuilderActivePolicy: Sendable {
    let block: PlaylistBuilderPolicyBlock
    let policy: PlaylistBuilderPolicy
    let bundleVersion: Int
}
