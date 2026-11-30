public struct ConversationTurnRequest: Sendable {
    public var modelID: String
    /// Gemini `thinkingLevel`, OpenAI `reasoning.effort`.
    public var thinking: String?
    public var maxOutputTokens: Int
    /// The deadline for the whole exchange, send and body read.
    public var timeoutSeconds: Double
    public var instruction: String
    public var tools: [ConversationToolDeclaration]
    public var items: [ConversationItem]
    /// Counts the conversation's turns from 0.
    public var turnIndex: Int
    /// 0 for the first send of this turn, then 1, 2, … for resends.
    public var sendIndex: Int

    public init(
        modelID: String,
        thinking: String?,
        maxOutputTokens: Int,
        timeoutSeconds: Double,
        instruction: String,
        tools: [ConversationToolDeclaration],
        items: [ConversationItem],
        turnIndex: Int,
        sendIndex: Int
    ) {
        self.modelID = modelID
        self.thinking = thinking
        self.maxOutputTokens = maxOutputTokens
        self.timeoutSeconds = timeoutSeconds
        self.instruction = instruction
        self.tools = tools
        self.items = items
        self.turnIndex = turnIndex
        self.sendIndex = sendIndex
    }
}

/// `input` includes `cached` and `write`; `output` includes `reasoning`.
public struct ConversationUsage: Sendable, Hashable {
    public var input: UInt64
    public var cached: UInt64
    public var write: UInt64
    public var output: UInt64
    public var reasoning: UInt64

    public init(input: UInt64, cached: UInt64, write: UInt64, output: UInt64, reasoning: UInt64) {
        self.input = input
        self.cached = cached
        self.write = write
        self.output = output
        self.reasoning = reasoning
    }
}

/// A turn the model finished. Its items go back to the provider in this order on the next turn.
public struct ConversationTurnReply: Sendable, Hashable {
    public var items: [ConversationModelItem]
    public var usage: ConversationUsage?

    public init(items: [ConversationModelItem], usage: ConversationUsage?) {
        self.items = items
        self.usage = usage
    }
}

/// Carries no provider text.
public enum ConversationFailure: String, Sendable, Hashable, CaseIterable, Codable {
    /// The key was removed, replaced or unreadable before a send; nothing reached the provider.
    case keyRequired = "key_required"
    case invalidKey = "invalid_key"
    case billingOrQuota = "billing_or_quota"
    case dailyLimit = "daily_limit"
    case rateLimited = "rate_limited"
    case modelUnavailable = "model_unavailable"
    case overloaded
    case timeout
    case unreachable
    case requestRejected = "request_rejected"
    case malformedAnswer = "malformed_answer"
    case malformedToolCall = "malformed_tool_call"
    /// A Gemini tool call without the signature its next turn needs; that turn is never sent.
    case missingSignature = "missing_signature"
    case outputLimit = "output_limit"
    case refused
    /// Google answered that the key is on its free tier, whatever else the answer says.
    case freeTier = "free_tier"

    /// Worth one more send of the same turn.
    public var isTransient: Bool {
        switch self {
        case .overloaded, .unreachable, .rateLimited: true
        case .keyRequired, .invalidKey, .billingOrQuota, .dailyLimit, .modelUnavailable, .timeout, .requestRejected,
             .malformedAnswer, .malformedToolCall, .missingSignature, .outputLimit, .refused, .freeTier: false
        }
    }

    /// The same conversation may be sent again as it stands: nothing about the request, the key or
    /// the account has to change first.
    public var allowsResume: Bool {
        switch self {
        case .unreachable, .timeout, .rateLimited, .overloaded: true
        case .keyRequired, .invalidKey, .billingOrQuota, .dailyLimit, .modelUnavailable, .requestRejected,
             .malformedAnswer, .malformedToolCall, .missingSignature, .outputLimit, .refused, .freeTier: false
        }
    }
}

public struct ConversationTurnError: Error, Sendable, Hashable {
    public var failure: ConversationFailure
    /// What a reply that ended badly was billed.
    public var usage: ConversationUsage?

    public init(_ failure: ConversationFailure, usage: ConversationUsage? = nil) {
        self.failure = failure
        self.usage = usage
    }
}

/// Implementations enforce the request's timeout and keep no reply beyond the call.
public protocol ConversationTransport: Sendable {
    func send(_ request: ConversationTurnRequest) async throws(ConversationTurnError) -> ConversationTurnReply
}
