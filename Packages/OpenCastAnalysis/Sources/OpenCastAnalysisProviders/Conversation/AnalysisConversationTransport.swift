import Foundation
import OpenCastAnalysis

/// Each send is paced, checked before dispatch, recorded once and classified as a one-shot send is.
public struct AnalysisConversationTransport: ConversationTransport {
    public let provider: AnalysisProvider

    private let urls: AnalysisProviderURLs
    private let key: AnalysisProviderKey
    private let exchange: AnalysisProviderExchange
    private let observer: (any ConversationSendObserver)?

    public init(
        provider: AnalysisProvider,
        endpoint: AnalysisProviderEndpoint,
        key: AnalysisProviderKey,
        preDispatch: @escaping AnalysisPreDispatchCheck,
        client: any AnalysisHTTPClient = URLSessionAnalysisHTTPClient(),
        pacer: AnalysisKeyPacer? = nil,
        observer: (any ConversationSendObserver)? = nil,
        logger: RedactingLogger = RedactingLogger(),
        clock: any AnalysisClock = AnalysisSystemClock()
    ) throws(AnalysisProviderConfigurationError) {
        self.provider = provider
        urls = try AnalysisProviderURLs(provider: provider, endpoint: endpoint)
        guard key.customEndpoint == nil else { throw .wrongAuthentication }
        self.key = key
        self.observer = observer
        exchange = AnalysisProviderExchange(
            provider: provider,
            client: client,
            pacer: pacer,
            observer: nil,
            logger: logger.redacting(key.value),
            clock: clock,
            verifier: SecretVerifier(secrets: [key.value]),
            preDispatch: preDispatch
        )
    }

    public func send(_ request: ConversationTurnRequest) async throws(ConversationTurnError) -> ConversationTurnReply {
        let built = build(request)
        var refusal: AnalysisProviderErrorClassification?
        if case .failure = built {
            refusal = AnalysisProviderErrorClassification(transport: .rejected(status: 0), listener: .requestRejected)
        }
        var signatureRefused = false
        let interpretation: ConversationInterpretation
        do throws(AnalysisProviderErrorClassification) {
            interpretation = try await exchange.exchange(
                timeoutSeconds: request.timeoutSeconds,
                refusal: refusal,
                perform: { (deadline, _) throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse in
                    guard case .success(let http) = built else { throw AnalysisHTTPFailure.network }
                    // The pacer and the key check may have waited; a run cancelled meanwhile sends nothing.
                    guard !Task.isCancelled else { throw AnalysisHTTPFailure.network }
                    return try await exchange.client.send(
                        http,
                        timeoutSeconds: deadline - exchange.clock.now(),
                        maximumBodyBytes: AnalysisProviderLimits.maxResponseBytes
                    )
                },
                interpret: { text in
                    let reply = provider == .google
                        ? GeminiConversationMapping.reply(fromBody: text)
                        : OpenAIConversationMapping.reply(fromBody: text)
                    return .init(value: reply, finishReason: reply.finishReason, usage: reply.usage)
                },
                classify: { status, retryAfter, body in
                    guard provider == .google else {
                        return OpenAIProviderErrors.classify(status: status, retryAfter: retryAfter, body: body)
                    }
                    // The shared table reads any 400 that mentions a model as an unavailable model.
                    if status == 400, GeminiConversationMapping.namesMissingSignature(body) {
                        signatureRefused = true
                        return AnalysisProviderErrorClassification(transport: .rejected(status: status), listener: .requestRejected)
                    }
                    return GeminiProviderErrors.classify(status: status, retryAfter: retryAfter, body: body, freeTierIsFinal: true)
                },
                record: { measures, failure, cancelled in record(request, measures, failure: failure, cancelled: cancelled) }
            )
        } catch {
            if case .failure(let refused) = built { throw ConversationTurnError(refused.failure) }
            if signatureRefused { throw ConversationTurnError(.missingSignature) }
            throw ConversationTurnError(error.freeTier ? .freeTier : ConversationFailure(error.listener))
        }
        let usage = interpretation.usage.map(ConversationUsage.init)
        if let failure = interpretation.failure { throw ConversationTurnError(failure, usage: usage) }
        return ConversationTurnReply(items: interpretation.items, usage: usage)
    }

    /// The request this turn would send; `nil` when the conversation maps to none.
    public func generateRequest(_ request: ConversationTurnRequest) -> AnalysisHTTPRequest? {
        try? build(request).get()
    }

    private func build(_ request: ConversationTurnRequest) -> Result<AnalysisHTTPRequest, ConversationMappingRefusal> {
        guard AnalysisProviderURLs.isValidModelID(request.modelID),
              let url = urls.url(path: urls.endpoint.generatePath, modelID: request.modelID)
        else {
            return .failure(.unmappable)
        }
        let body = provider == .google
            ? GeminiConversationMapping.body(for: request)
            : OpenAIConversationMapping.body(for: request)
        return body.map { AnalysisHTTPRequest(method: "POST", url: url, headers: headers, body: Data(JSONWriter.string($0).utf8)) }
    }

    private var headers: [AnalysisHTTPHeader] {
        let own = provider == .google
            ? [AnalysisHTTPHeader("content-type", "application/json"), AnalysisHTTPHeader("x-goog-api-key", key.value)]
            : [AnalysisHTTPHeader("authorization", "Bearer \(key.value)"), AnalysisHTTPHeader("content-type", "application/json")]
        return own + urls.versionHeaders
    }

    private func record(
        _ request: ConversationTurnRequest,
        _ measures: AnalysisProviderExchange.Measures,
        failure: AnalysisProviderFailure?,
        cancelled: Bool
    ) {
        let send = ConversationSendRecord(
            provider: provider,
            modelID: AnalysisProviderExchange.observableModelID(request.modelID, verifier: exchange.verifier),
            turnIndex: request.turnIndex,
            sendIndex: request.sendIndex,
            status: measures.status,
            finishReason: measures.finishReason,
            failure: failure,
            cancelled: cancelled,
            freeTier: measures.freeTier,
            usage: measures.usage,
            pacedSeconds: measures.pacedSeconds,
            exchangeSeconds: measures.exchangeSeconds
        )
        observer?.record(send)
        exchange.logger.log(send.line)
    }
}

extension AnalysisConversationTransport: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "AnalysisConversationTransport(host: \(provider.pinnedHost ?? ""))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["provider": provider.rawValue]) }
}
