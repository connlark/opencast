import CryptoKit
import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders

/// Holds ids, closed values and numbers only: no key, no transcript or provider text, no URL.
/// Written before the first dispatch; a killed run resumes under the same id, so the trial counts
/// it once.
nonisolated struct AnalysisRunRecord: Codable, Sendable, Hashable, Identifiable {
    enum State: String, Codable, Sendable, Hashable {
        /// Written before the first send; still running, or killed.
        case dispatched
        case finished
        case failed
        /// The continued-processing card expired; resumable.
        case expired
        case cancelled
    }

    enum Route: String, Codable, Sendable, Hashable {
        case direct
        case trial
    }

    enum PolicySource: String, Codable, Sendable, Hashable {
        case baked
        case downloaded
    }

    /// Chapters & Summary uses window 0 only.
    enum WindowVerdict: String, Codable, Sendable, Hashable {
        case dispatched
        case answered
        case repairing
        case accepted
        case failed
        case cancelled
    }

    struct Window: Codable, Sendable, Hashable {
        var verdict: WindowVerdict
        var sends: Int
    }

    let id: String
    let feature: AnalysisFeature
    /// The app's episode id (itself a digest).
    let episodeID: String
    /// Never the podcast id itself: it is a feed URL and may carry credentials.
    let podcastDigest: String
    let transcriptFingerprint: String
    /// A run resumes only on a request that digests to this: a SHA-256 of the request without the
    /// members allowed to change while it is open.
    let inputDigest: String?
    private let customCredentialDigest: Data?
    let customEndpointID: UUID?
    let route: Route
    let provider: AnalysisProvider
    let modelID: String
    let modelLabel: String
    let bundleVersion: Int
    let policySource: PolicySource
    let policyRevision: String
    let startedAt: Date
    var state: State
    /// Keyed by the window index as a decimal string.
    var windows: [String: Window]
    var inputTokens: UInt64
    var outputTokens: UInt64
    var costUSD: Double?
    var pacedSeconds: Double
    var exchangeSeconds: Double
    /// `completed`, or the run's failure code (`AnalysisFailureCode`).
    var outcomeCode: String?
    /// An `AnalysisProviderFailure` raw value.
    var listenerFailure: String?
    var background: Bool?
    /// Direct runs only; a run that ended without it is counted at the next launch.
    var usageRecorded: Bool?
    var finishedAt: Date?
    /// The trial took the run over from a free-tier key; a resume keeps its failure policy from it.
    var freeTier: Bool?
    /// The direct run this one took over from; decides which of two open records remains.
    var handoverOf: String?

    enum CodingKeys: String, CodingKey {
        case id
        case feature
        case episodeID = "episode_id"
        case podcastDigest = "podcast_digest"
        case transcriptFingerprint = "transcript_fingerprint"
        case inputDigest = "input_digest"
        case customCredentialDigest = "custom_credential_digest"
        case customEndpointID = "custom_endpoint_id"
        case route
        case provider
        case modelID = "model_id"
        case modelLabel = "model_label"
        case bundleVersion = "bundle_version"
        case policySource = "policy_source"
        case policyRevision = "policy_revision"
        case startedAt = "started_at"
        case state
        case windows
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case costUSD = "cost_usd"
        case pacedSeconds = "paced_seconds"
        case exchangeSeconds = "exchange_seconds"
        case outcomeCode = "outcome_code"
        case listenerFailure = "listener_failure"
        case background
        case usageRecorded = "usage_recorded"
        case finishedAt = "finished_at"
        case freeTier = "free_tier"
        case handoverOf = "handover_of"
    }
}

nonisolated extension AnalysisRunRecord {
    init(
        id: String = UUID().uuidString,
        feature: AnalysisFeature,
        episodeID: String,
        podcastID: String,
        transcriptFingerprint: String,
        inputDigest: String? = nil,
        resolution: AnalysisRouteResolution,
        policy: AnalysisRoutePolicy,
        startedAt: Date = .now,
        freeTier: Bool? = nil,
        handoverOf: String? = nil
    ) {
        self.id = id
        self.feature = feature
        self.episodeID = episodeID
        podcastDigest = Self.digest(podcastID)
        self.transcriptFingerprint = transcriptFingerprint
        self.inputDigest = inputDigest
        customEndpointID = resolution.customEndpointID
        customCredentialDigest = resolution.provider == .custom
            ? resolution.key.map { Self.customDigest(runID: id, credentialDigest: $0.digest) }
            : nil
        route = if case .direct = resolution.route { .direct } else { .trial }
        provider = resolution.provider ?? policy.model.provider
        modelID = policy.model.modelID
        modelLabel = policy.model.label
        bundleVersion = policy.bundleVersion
        policySource = if case .downloaded = policy.source { .downloaded } else { .baked }
        policyRevision = policy.revision
        self.startedAt = startedAt
        state = .dispatched
        windows = [:]
        inputTokens = 0
        outputTokens = 0
        pacedSeconds = 0
        exchangeSeconds = 0
        self.freeTier = freeTier
        self.handoverOf = handoverOf
    }
}

nonisolated extension AnalysisRunRecord {
    var hasBillableUsage: Bool {
        route == .direct && (inputTokens > 0 || outputTokens > 0 || costUSD != nil)
    }

    func matchesCustomCredential(_ digest: Data) -> Bool {
        customCredentialDigest == Self.customDigest(runID: id, credentialDigest: digest)
    }

    private static func customDigest(runID: String, credentialDigest: Data) -> Data {
        Data(SHA256.hash(data: Data(runID.utf8) + credentialDigest))
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
