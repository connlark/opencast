import Foundation
import OpenCastAnalysis

public struct CustomAnalysisTransport: AnalysisKeyedTransport {
    public var provider: AnalysisProvider { .custom }

    private let endpoint: CustomAnalysisEndpoint
    private let headers: [AnalysisHTTPHeader]
    private let exchange: AnalysisProviderExchange
    private let responseVerifier: SecretVerifier
    private let shortValues: [String]

    public init(
        endpoint: CustomAnalysisEndpoint,
        runID: String = UUID().uuidString,
        client: any AnalysisHTTPClient = URLSessionAnalysisHTTPClient(),
        pacer: AnalysisKeyPacer? = nil,
        observer: (any AnalysisProviderSendObserver)? = nil,
        logger: RedactingLogger = RedactingLogger(),
        clock: any AnalysisClock = AnalysisSystemClock(),
        preDispatch: AnalysisPreDispatchCheck? = nil
    ) {
        self.endpoint = endpoint
        let safeID = (1...128).contains(runID.utf8.count) && runID.utf8.allSatisfy { (33...126).contains($0) }
            ? runID : UUID().uuidString
        let custom = endpoint.headers.map {
            AnalysisHTTPHeader($0.name, $0.value.replacing(CustomAnalysisEndpoint.runIDPlaceholder, with: safeID))
        }
        headers = [
            AnalysisHTTPHeader("authorization", "Bearer \(endpoint.key.value)"),
            AnalysisHTTPHeader("user-agent", "opencast/1"),
        ] + custom
        let secrets = endpoint.secrets + custom.map(\.value)
        var responseSecrets: [String] = []
        var short: [String] = []
        for secret in Set(secrets) {
            let literal = JSONWriter.string(.string(secret))
            if secret.utf8.count < SecretVerifier.windowLength {
                short.append(literal)
            } else {
                responseSecrets.append(secret)
                if literal.contains("\\") { responseSecrets.append(String(literal.dropFirst().dropLast())) }
            }
        }
        shortValues = short
        responseVerifier = SecretVerifier(secrets: responseSecrets)
        exchange = AnalysisProviderExchange(
            provider: .custom, client: client, pacer: pacer, observer: observer,
            logger: logger.redacting(secrets), clock: clock,
            verifier: SecretVerifier(secrets: secrets), preDispatch: preDispatch
        )
    }

    public func send(_ request: AnalysisProviderRequest) async throws(AnalysisTransportError) -> AnalysisProviderReply {
        let body = OpenAIChatCompletionsMapping.body(
            feature: request.feature, model: request.model, payload: request.payload, endpoint: endpoint
        )
        return try await exchange.send(
            request, http: body.map(completion), interpret: interpret, classify: classify
        )
    }

    public func countTokens(
        feature: AnalysisFeature,
        model: AnalysisModelEntry,
        payload: JSONValue,
        thinking: String?
    ) async -> AnalysisTokenCount {
        let body = OpenAIChatCompletionsMapping.body(feature: feature, model: model, payload: payload, endpoint: endpoint)
        return .estimate(bytes: JSONWriter.byteCount(body ?? payload))
    }

    public func testKey(model: AnalysisModelEntry) async -> AnalysisKeyTestResult {
        switch await probe() {
        case .success: .accepted
        case .failure(let failure): .failed(failure)
        }
    }

    public func probe() async -> Result<CustomAnalysisCapabilities, AnalysisProviderFailure> {
        if endpoint.isOpenRouter {
            guard !Task.isCancelled else { return .failure(.unreachable) }
            var check = AnalysisHTTPRequest(method: "GET", url: endpoint.baseURL.appending(path: "key"), headers: headers, body: nil)
            check.connectivity = .custom
            switch await exchange.auxiliary(check) {
            case .failure(let failure): return .failure(failure.listener)
            case .success(let reply):
                guard (200..<300).contains(reply.status) else {
                    return .failure(classify(reply.status, reply.retryAfter, reply.text).listener)
                }
                let root = ProviderJSON.parse(reply.text)
                guard case .object = root?["data"], ProviderJSON.isAbsent(root?["error"]) else { return .failure(.malformedAnswer) }
            }
        }
        var capabilities = endpoint.capabilities
        while !Task.isCancelled {
            var http = completion(OpenAIChatCompletionsMapping.probe(endpoint.with(capabilities: capabilities)))
            http.connectivity = .probe
            switch await exchange.auxiliary(http) {
            case .failure(let failure):
                return .failure(failure.listener)
            case .success(let reply):
                if (200..<300).contains(reply.status) {
                    let interpretation = interpret(reply.text)
                    if let failure = interpretation.failure { return .failure(failure.listener) }
                    guard case .answer(let answer) = interpretation.reply, let text = answer.texts.first,
                          ProviderJSON.parse(text) == .object(["ok": .bool(true)])
                    else { return .failure(.malformedAnswer) }
                    return .success(capabilities)
                }
                guard !endpoint.isOpenRouter, reply.status == 400 || reply.status == 422,
                      capabilities.adapt(to: reply.text)
                else { return .failure(classify(reply.status, reply.retryAfter, reply.text).listener) }
            }
        }
        return .failure(.unreachable)
    }

    private func completion(_ body: JSONValue) -> AnalysisHTTPRequest {
        var http = AnalysisHTTPRequest(
            method: "POST", url: endpoint.baseURL.appending(path: "chat/completions"),
            headers: headers + [AnalysisHTTPHeader("content-type", "application/json")],
            body: Data(JSONWriter.string(body).utf8)
        )
        http.connectivity = .custom
        return http
    }

    private func interpret(_ text: String) -> AnalysisProviderInterpretation {
        OpenAIChatCompletionsMapping.answer(fromBody: text, openRouter: endpoint.isOpenRouter) { content in
            guard responseVerifier.verifyAppText(content) == .clean else { return false }
            if !content.contains("\\"), shortValues.isEmpty { return true }
            guard let decoded = ProviderJSON.parse(content) else { return false }
            let canonical = JSONWriter.string(decoded)
            // A header like "1" can be an ordinary segment number. Match short values only as complete strings.
            return responseVerifier.verifyAppText(canonical) == .clean && !shortValues.contains { canonical.contains($0) }
        }
    }

    private func classify(_ status: Int, _ retryAfter: String?, _ body: String) -> AnalysisProviderErrorClassification {
        OpenAIChatCompletionsMapping.classify(status: status, retryAfter: retryAfter, body: body, openRouter: endpoint.isOpenRouter)
    }
}

private extension CustomAnalysisCapabilities {
    mutating func adapt(to body: String) -> Bool {
        guard let error = ProviderJSON.parse(body)?["error"] else { return false }
        let param = error["param"]?.stringValue
        let message = error["message"]?.stringValue?.lowercased() ?? ""
        if !maxCompletionTokens, param == "max_tokens" || message.contains("max_completion_tokens") {
            maxCompletionTokens = true
        } else if reasoningEffort, param == "reasoning_effort" || message.contains("reasoning_effort") {
            reasoningEffort = false
        } else if schema, param == "response_format" || message.contains("response_format") || message.contains("json_schema") {
            schema = false
        } else {
            return false
        }
        return true
    }
}

extension CustomAnalysisTransport: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "CustomAnalysisTransport(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
