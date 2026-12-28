import Foundation

nonisolated struct EpisodeAdAnalysisDocument: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var episodeID: String
    var podcastID: String
    var requestID: String
    var transcriptFingerprint: String
    var transcriptUpdatedAt: Date
    var transcriptSegmentCount: Int
    var transcriptState: EpisodeTranscriptState
    var model: String
    var usesCustomEndpoint: Bool
    var customEndpointID: UUID?
    var policy: String
    var policyRevision: String?
    var spans: [EpisodeAdAnalysisSpan]
    var warnings: [String]
    var usage: EpisodeAdAnalysisUsage?
    var createdAt: Date
    var updatedAt: Date

    var isCustomAnalysis: Bool {
        usesCustomEndpoint || model == "custom" || customEndpointID != nil
    }

    func allowsAutoSkip(customAutoSkipID: UUID?) -> Bool {
        if let customEndpointID {
            return customEndpointID == customAutoSkipID
        }
        return !isCustomAnalysis
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case episodeID
        case podcastID
        case requestID
        case transcriptFingerprint
        case transcriptUpdatedAt
        case transcriptSegmentCount
        case transcriptState
        case model
        case usesCustomEndpoint
        case customEndpointID
        case policy
        case policyRevision
        case spans
        case warnings
        case usage
        case createdAt
        case updatedAt
    }

    init(
        schemaVersion: Int,
        episodeID: String,
        podcastID: String,
        requestID: String,
        transcriptFingerprint: String,
        transcriptUpdatedAt: Date,
        transcriptSegmentCount: Int,
        transcriptState: EpisodeTranscriptState = .completed,
        model: String,
        policy: String,
        spans: [EpisodeAdAnalysisSpan],
        warnings: [String],
        usage: EpisodeAdAnalysisUsage?,
        createdAt: Date,
        updatedAt: Date,
        policyRevision: String? = nil,
        usesCustomEndpoint: Bool = false,
        customEndpointID: UUID? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.episodeID = episodeID
        self.podcastID = podcastID
        self.requestID = requestID
        self.transcriptFingerprint = transcriptFingerprint
        self.transcriptUpdatedAt = transcriptUpdatedAt
        self.transcriptSegmentCount = transcriptSegmentCount
        self.transcriptState = transcriptState
        self.model = model
        self.usesCustomEndpoint = usesCustomEndpoint
        self.customEndpointID = customEndpointID
        self.policy = policy
        self.policyRevision = policyRevision
        self.spans = spans
        self.warnings = warnings
        self.usage = usage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        episodeID = try container.decode(String.self, forKey: .episodeID)
        podcastID = try container.decode(String.self, forKey: .podcastID)
        requestID = try container.decode(String.self, forKey: .requestID)
        transcriptFingerprint = try container.decode(String.self, forKey: .transcriptFingerprint)
        transcriptUpdatedAt = try container.decode(Date.self, forKey: .transcriptUpdatedAt)
        transcriptSegmentCount = try container.decode(Int.self, forKey: .transcriptSegmentCount)
        transcriptState = try container.decodeIfPresent(
            EpisodeTranscriptState.self,
            forKey: .transcriptState
        ) ?? .completed
        model = try container.decode(String.self, forKey: .model)
        usesCustomEndpoint = try container.decodeIfPresent(Bool.self, forKey: .usesCustomEndpoint) ?? false
        customEndpointID = try container.decodeIfPresent(UUID.self, forKey: .customEndpointID)
        policy = try container.decode(String.self, forKey: .policy)
        policyRevision = try container.decodeIfPresent(String.self, forKey: .policyRevision)
        spans = try container.decode([EpisodeAdAnalysisSpan].self, forKey: .spans)
        warnings = try container.decode([String].self, forKey: .warnings)
        usage = try container.decodeIfPresent(EpisodeAdAnalysisUsage.self, forKey: .usage)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }
}
