import OpenCastAnalysis

/// A 2xx reply as a mapper read it. `failure` is set when the model's turn did not finish; its
/// items are then dropped.
struct ConversationInterpretation: Sendable {
    var items: [ConversationModelItem] = []
    var failure: ConversationFailure?
    var finishReason: AnalysisFinishReason?
    var usage: AnalysisBilledUsage?

    static func failed(
        _ failure: ConversationFailure,
        finishReason: AnalysisFinishReason? = .malformedResponse,
        usage: AnalysisBilledUsage? = nil
    ) -> ConversationInterpretation {
        ConversationInterpretation(failure: failure, finishReason: finishReason, usage: usage)
    }
}

/// Why a mapper built no request. Nothing is sent.
enum ConversationMappingRefusal: Error, Sendable, Hashable {
    case missingSignature
    case unmappable

    var failure: ConversationFailure {
        switch self {
        case .missingSignature: .missingSignature
        case .unmappable: .requestRejected
        }
    }
}

extension ConversationUsage {
    init(_ billed: AnalysisBilledUsage) {
        self.init(input: billed.input, cached: billed.cached, write: billed.write, output: billed.output, reasoning: billed.reasoning)
    }
}

extension ConversationFailure {
    init(_ failure: AnalysisProviderFailure) {
        self = switch failure {
        case .invalidKey: .invalidKey
        case .billingOrQuota: .billingOrQuota
        case .dailyLimit: .dailyLimit
        case .rateLimited: .rateLimited
        case .modelUnavailable, .noMatchingProvider: .modelUnavailable
        case .overloaded: .overloaded
        case .timeout: .timeout
        case .malformedAnswer: .malformedAnswer
        case .unreachable, .localNetworkDenied: .unreachable
        case .keyRequired: .keyRequired
        case .requestRejected, .trialExhausted, .trialRunBound, .trialPaused, .trialUnavailable: .requestRejected
        }
    }
}

extension JSONValue {
    /// False when the parser kept a placeholder for a string or a container it could not hold, so
    /// writing the value back would not give the provider what it sent.
    var roundTrips: Bool {
        switch self {
        case .unpairedSurrogateString, .tooDeepContainer: false
        case .null, .bool, .number, .string, .unrepresentableNumber: true
        case .array(let values): values.allSatisfy(\.roundTrips)
        case .object(let members): members.allSatisfy { !$0.keyHasUnpairedSurrogate && $0.value.roundTrips }
        }
    }

    /// The parser keeps an integer literal exactly and any other number as a binary double. A
    /// decimal of at most 15 significant digits survives a double, so a double whose shortest
    /// form is that short writes back as the number sent.
    var numbersAreExact: Bool {
        switch self {
        case .number(.double(let value)): value.isFinite && Self.shortestDigitCount(value) <= 15
        case .unrepresentableNumber: false
        case .null, .bool, .number, .string, .unpairedSurrogateString, .tooDeepContainer: true
        case .array(let values): values.allSatisfy(\.numbersAreExact)
        case .object(let members): members.allSatisfy(\.value.numbersAreExact)
        }
    }

    private static func shortestDigitCount(_ value: Double) -> Int {
        let digits = value.description.prefix { $0 != "e" }.filter(\.isWholeNumber).drop { $0 == "0" }
        return digits.count - digits.reversed().prefix { $0 == "0" }.count
    }
}
