import Foundation
import OpenCastAnalysis

nonisolated struct PlaylistBuilderRunsExportEntry: Encodable, Sendable, Equatable {
    let runID: String
    let provider: String
    let modelID: String
    let policyRevision: String
    let bundleVersion: Int
    let startedAt: Date
    let endedAt: Date
    let requests: Int
    let sends: Int
    let toolCalls: Int
    /// Every tool's raw value, zeros included.
    let toolCallsByTool: [String: Int]
    let outcome: String?
    let failure: String?
    let limit: String?
    let inputTokens: Int
    let outputTokens: Int
    let freeTier: Bool
    let draftsStanding: Int
    let saved: String?

    init(_ summary: PlaylistBuilderRunSummary) {
        runID = summary.runID.uuidString
        provider = summary.provider.rawValue
        modelID = AnalysisRunsExportGrammar.modelID(summary.modelID)
        policyRevision = AnalysisRunsExportGrammar.policyRevision(summary.policyRevision)
        bundleVersion = summary.bundleVersion
        startedAt = summary.startedAt
        endedAt = summary.endedAt
        requests = summary.requests
        sends = summary.sends
        toolCallsByTool = Dictionary(uniqueKeysWithValues: PlaylistBuilderTool.allCases.map { tool in
            (tool.rawValue, summary.toolCalls[tool.rawValue] ?? 0)
        })
        toolCalls = toolCallsByTool.values.reduce(0, +)
        outcome = summary.outcome.map { raw in
            Self.outcomeNames.contains(raw) ? raw : AnalysisRunsExportGrammar.invalid
        }
        failure = summary.failure.map { raw in
            ConversationFailure(rawValue: raw)?.rawValue ?? AnalysisRunsExportGrammar.invalid
        }
        limit = summary.limit.map { raw in
            PlaylistBuilderLimit(rawValue: raw)?.rawValue ?? AnalysisRunsExportGrammar.invalid
        }
        inputTokens = summary.inputTokens
        outputTokens = summary.outputTokens
        freeTier = summary.freeTier
        draftsStanding = summary.draftsStanding
        saved = summary.saved?.rawValue
    }

    /// `PlaylistBuilderOutcome.name`'s values.
    private static let outcomeNames: Set<String> = ["proposed", "no_proposal", "stopped", "cap_reached", "failed"]

    enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case provider
        case modelID = "model_id"
        case policyRevision = "policy_revision"
        case bundleVersion = "bundle_version"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case requests
        case sends
        case toolCalls = "tool_calls"
        case toolCallsByTool = "tool_calls_by_tool"
        case outcome
        case failure
        case limit
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case freeTier = "free_tier"
        case draftsStanding = "drafts_standing"
        case saved
    }

    /// Optional fields encode as `null` so every entry has the same keys.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(runID, forKey: .runID)
        try container.encode(provider, forKey: .provider)
        try container.encode(modelID, forKey: .modelID)
        try container.encode(policyRevision, forKey: .policyRevision)
        try container.encode(bundleVersion, forKey: .bundleVersion)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encode(endedAt, forKey: .endedAt)
        try container.encode(requests, forKey: .requests)
        try container.encode(sends, forKey: .sends)
        try container.encode(toolCalls, forKey: .toolCalls)
        try container.encode(toolCallsByTool, forKey: .toolCallsByTool)
        try container.encode(outcome, forKey: .outcome)
        try container.encode(failure, forKey: .failure)
        try container.encode(limit, forKey: .limit)
        try container.encode(inputTokens, forKey: .inputTokens)
        try container.encode(outputTokens, forKey: .outputTokens)
        try container.encode(freeTier, forKey: .freeTier)
        try container.encode(draftsStanding, forKey: .draftsStanding)
        try container.encode(saved, forKey: .saved)
    }
}
