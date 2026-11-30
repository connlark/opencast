import OpenCastAnalysis
import Synchronization

/// Never carries provider text, a header or the key: every field is a closed value, a number or
/// a scrubbed model id.
public struct ConversationSendRecord: Sendable, Hashable {
    public var provider: AnalysisProvider
    public var modelID: String
    public var turnIndex: Int
    public var sendIndex: Int
    public var status: Int?
    public var finishReason: AnalysisFinishReason?
    public var failure: AnalysisProviderFailure?
    public var cancelled: Bool
    public var freeTier: Bool
    public var usage: AnalysisBilledUsage?
    public var pacedSeconds: Double
    public var exchangeSeconds: Double

    public init(
        provider: AnalysisProvider,
        modelID: String,
        turnIndex: Int,
        sendIndex: Int,
        status: Int?,
        finishReason: AnalysisFinishReason?,
        failure: AnalysisProviderFailure?,
        cancelled: Bool = false,
        freeTier: Bool = false,
        usage: AnalysisBilledUsage?,
        pacedSeconds: Double,
        exchangeSeconds: Double
    ) {
        self.provider = provider
        self.modelID = AnalysisProviderSendRecord.scrubbedModelID(modelID)
        self.turnIndex = turnIndex
        self.sendIndex = sendIndex
        self.status = status
        self.finishReason = finishReason
        self.failure = failure
        self.cancelled = cancelled
        self.freeTier = freeTier
        self.usage = usage
        self.pacedSeconds = pacedSeconds
        self.exchangeSeconds = exchangeSeconds
    }

    var line: String {
        var parts = [
            "turn provider=\(provider.rawValue)",
            "model=\(modelID)",
            "turn_index=\(turnIndex)",
            "send_index=\(sendIndex)",
            "status=\(status.map(String.init) ?? "none")",
        ]
        if cancelled {
            parts.append("outcome=cancelled")
        } else if let failure {
            parts.append("outcome=failed class=\(failure.rawValue)")
        } else {
            parts.append("outcome=answered finish=\(finishReason?.rawValue ?? "none")")
        }
        if let usage {
            parts.append("input=\(usage.input) cached=\(usage.cached) write=\(usage.write) output=\(usage.output) reasoning=\(usage.reasoning)")
        }
        parts.append("paced_ms=\(AnalysisProviderExchange.milliseconds(pacedSeconds)) exchange_ms=\(AnalysisProviderExchange.milliseconds(exchangeSeconds))")
        return parts.joined(separator: " ")
    }
}

public protocol ConversationSendObserver: Sendable {
    func record(_ send: ConversationSendRecord)
}

/// In completion order.
public final class ConversationSendLog: ConversationSendObserver {
    private let storage = Mutex<[ConversationSendRecord]>([])

    public init() {}

    public func record(_ send: ConversationSendRecord) {
        storage.withLock { $0.append(send) }
    }

    public var sends: [ConversationSendRecord] {
        storage.withLock { $0 }
    }
}
