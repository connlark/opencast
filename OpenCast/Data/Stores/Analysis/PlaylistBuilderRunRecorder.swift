import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import Synchronization

nonisolated final class PlaylistBuilderRunRecorder: ConversationSendObserver {
    private struct Totals {
        var input: UInt64 = 0
        var output: UInt64 = 0
        var sends = 0
        var freeTier = false
    }

    let runID: UUID
    let provider: AnalysisProvider
    let modelID: String
    let policyRevision: String
    let bundleVersion: Int
    let startedAt: Date
    private let totals = Mutex(Totals())

    init(
        runID: UUID,
        provider: AnalysisProvider,
        modelID: String,
        policyRevision: String,
        bundleVersion: Int,
        startedAt: Date
    ) {
        self.runID = runID
        self.provider = provider
        self.modelID = modelID
        self.policyRevision = policyRevision
        self.bundleVersion = bundleVersion
        self.startedAt = startedAt
    }

    /// `input` already includes cached and written tokens, and `output` includes reasoning.
    func record(_ send: ConversationSendRecord) {
        totals.withLock { totals in
            totals.sends += 1
            totals.freeTier = totals.freeTier || send.freeTier
            if let usage = send.usage {
                totals.input = Self.saturatingSum(totals.input, usage.input)
                totals.output = Self.saturatingSum(totals.output, usage.output)
            }
        }
    }

    var billedTokens: (input: Int, output: Int) {
        totals.withLock { totals in
            (input: Int(clamping: totals.input), output: Int(clamping: totals.output))
        }
    }

    func summary(
        requests: [PlaylistBuilderRequestOutcome],
        saved: PlaylistBuilderSavedKind?,
        endedAt: Date
    ) -> PlaylistBuilderRunSummary {
        let current = totals.withLock { $0 }
        let last = requests.last
        let failure: ConversationFailure? = if case .failed(let failure)? = last?.outcome { failure } else { nil }
        var toolCalls: [String: Int] = [:]
        for request in requests {
            for (tool, count) in request.toolCalls {
                toolCalls[tool.rawValue, default: 0] += count
            }
        }
        return PlaylistBuilderRunSummary(
            runID: runID,
            startedAt: startedAt,
            endedAt: endedAt,
            provider: provider,
            modelID: modelID,
            policyRevision: policyRevision,
            bundleVersion: bundleVersion,
            requests: requests.count,
            sends: current.sends,
            toolCalls: toolCalls,
            outcome: last?.outcome.name,
            failure: failure?.rawValue,
            limit: last?.limit?.rawValue,
            inputTokens: Int(clamping: current.input),
            outputTokens: Int(clamping: current.output),
            freeTier: current.freeTier,
            draftsStanding: last?.draftsStanding ?? 0,
            saved: saved
        )
    }

    private static func saturatingSum(_ total: UInt64, _ addend: UInt64) -> UInt64 {
        let (sum, overflow) = total.addingReportingOverflow(addend)
        return overflow ? .max : sum
    }
}
