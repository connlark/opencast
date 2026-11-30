import OpenCastAnalysis
import OpenCastAnalysisProviders

nonisolated struct PlaylistBuilderRoute: Sendable {
    let provider: AnalysisProvider
    let key: AnalysisProviderKey
    let model: AnalysisModelEntry
    let block: PlaylistBuilderPolicyBlock
    let policy: PlaylistBuilderPolicy
    let bundleVersion: Int
}
