import OpenCastAnalysis

nonisolated extension ConversationFailure {
    var returnsRequestToField: Bool {
        switch self {
        case .dailyLimit, .billingOrQuota, .requestRejected, .malformedAnswer, .malformedToolCall, .outputLimit, .refused:
            true
        case .keyRequired, .invalidKey, .rateLimited, .modelUnavailable, .overloaded, .timeout, .unreachable,
             .missingSignature, .freeTier:
            false
        }
    }
}
