import Foundation
import OpenCastAnalysis

/// Closed values and numbers only: no title, request or search text, and no handle.
nonisolated struct PlaylistBuilderRunSummary: Codable, Sendable, Equatable {
    var runID: UUID
    var startedAt: Date
    var endedAt: Date
    var provider: AnalysisProvider
    var modelID: String
    var policyRevision: String
    var bundleVersion: Int
    var requests: Int
    var sends: Int
    /// Keyed by `PlaylistBuilderTool` raw value.
    var toolCalls: [String: Int]
    // Raw values, not the package's enums, so a file from a newer build still decodes and is
    // pruned; the export checks each one again.
    var outcome: String?
    var failure: String?
    var limit: String?
    var inputTokens: Int
    var outputTokens: Int
    var freeTier: Bool
    var draftsStanding: Int
    var saved: PlaylistBuilderSavedKind?
}
