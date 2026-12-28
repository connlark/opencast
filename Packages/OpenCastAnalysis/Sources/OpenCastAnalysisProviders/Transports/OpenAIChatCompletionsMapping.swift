import Foundation
import OpenCastAnalysis

enum OpenAIChatCompletionsMapping {
    static func body(
        feature: AnalysisFeature,
        model: AnalysisModelEntry,
        payload: JSONValue,
        endpoint: CustomAnalysisEndpoint
    ) -> JSONValue? {
        guard feature != .playlistBuilder, model.provider == .custom,
              let contents = payload["contents"]?.arrayValue, !contents.isEmpty,
              let schema = payload["generationConfig"]?["responseJsonSchema"]
        else { return nil }
        var messages: [JSONValue] = []
        if let system = payload["systemInstruction"].flatMap(OpenAIResponsesMapping.text(of:)) {
            messages.append(message("system", system))
        }
        for content in contents {
            guard let text = OpenAIResponsesMapping.text(of: content) else { return nil }
            messages.append(message(content["role"] == .string("model") ? "assistant" : "user", text))
        }
        return body(
            messages: messages, schema: schema, name: OpenAIResponsesMapping.schemaName(for: feature),
            cap: model.maxOutputTokens, endpoint: endpoint
        )
    }

    static func probe(_ endpoint: CustomAnalysisEndpoint) -> JSONValue {
        body(
            messages: [message("user", #"Return only the JSON object {"ok":true}."#)],
            schema: .object([
                "type": .string("object"),
                "properties": .object(["ok": .object(["type": .string("boolean")])]),
                "required": .array([.string("ok")]),
            ]),
            name: "endpoint_check", cap: 1024, endpoint: endpoint
        )
    }

    private static func message(_ role: String, _ content: String) -> JSONValue {
        .object(["role": .string(role), "content": .string(content)])
    }

    private static func body(
        messages: [JSONValue], schema: JSONValue, name: String, cap: Int, endpoint: CustomAnalysisEndpoint
    ) -> JSONValue {
        var messages = messages
        let capabilities = endpoint.capabilities
        let closed = OpenAIResponsesMapping.closedSchema(schema)
        var fields = [
            JSONMember("model", .string(endpoint.modelID)),
            JSONMember(capabilities.maxCompletionTokens ? "max_completion_tokens" : "max_tokens", .integer(cap)),
        ]
        if capabilities.schema || endpoint.isOpenRouter {
            fields.append(JSONMember("response_format", .object([
                "type": .string("json_schema"),
                "json_schema": .object(["name": .string(name), "strict": .bool(true), "schema": closed]),
            ])))
        } else {
            messages.insert(message("system", "Return only JSON conforming to this schema.\n\(JSONWriter.string(closed))"), at: 0)
        }
        fields.append(JSONMember("messages", .array(messages)))
        if capabilities.reasoningEffort {
            fields.append(JSONMember("reasoning_effort", .string(endpoint.thinking)))
        }
        if endpoint.isOpenRouter {
            var options = [JSONMember("require_parameters", .bool(true))]
            if endpoint.denyDataCollection { options.append(JSONMember("data_collection", .string("deny"))) }
            fields.append(JSONMember("provider", .object(options)))
        }
        return .object(fields)
    }

    static func billedUsage(_ usage: JSONValue?, openRouter: Bool) -> AnalysisBilledUsage? {
        let tokens = OpenAIResponsesMapping.billedUsage(usage, chat: true)
        guard openRouter, case .number(let cost) = usage?["cost"], cost.doubleValue.isFinite, cost.doubleValue >= 0 else {
            return tokens
        }
        var billed = tokens ?? AnalysisBilledUsage(input: 0, cached: 0, write: 0, output: 0, reasoning: 0)
        billed.costUSD = cost.doubleValue
        return billed
    }

    static func answer(fromBody text: String, openRouter: Bool, accepts: (String) -> Bool) -> AnalysisProviderInterpretation {
        let root = ProviderJSON.parse(text)
        let billed = billedUsage(root?["usage"], openRouter: openRouter)
        func result(
            _ reason: AnalysisFinishReason,
            texts: [String] = [],
            failure: AnalysisProviderErrorClassification? = nil
        ) -> AnalysisProviderInterpretation {
            let answer = AnalysisProviderAnswer(
                texts: texts, finishReason: reason.rawValue, usage: billed.map(OpenAIResponsesMapping.neutralUsage)
            )
            return AnalysisProviderInterpretation(reply: .answer(answer), finishReason: reason, usage: billed, failure: failure)
        }
        guard let root, case .object = root else { return result(.malformedResponse) }
        guard ProviderJSON.isAbsent(root["error"]) else {
            if let code = ProviderJSON.count(root["error"]?["code"]), (400...599).contains(code) {
                return result(.failed, failure: classify(status: Int(code), retryAfter: nil, body: text, openRouter: openRouter))
            }
            return result(.failed, failure: .init(transport: .rejected(status: 200), listener: .malformedAnswer))
        }
        guard let choices = root["choices"]?.arrayValue, choices.count == 1, let choice = choices.first,
              ProviderJSON.isAbsent(choice["error"])
        else { return result(.malformedResponse) }
        switch choice["finish_reason"]?.stringValue {
        case "length": return result(.maxTokens)
        case "content_filter": return result(.contentFilter)
        case "stop": break
        default: return result(.malformedResponse)
        }
        guard let message = choice["message"], ProviderJSON.isAbsent(message["refusal"]),
              ProviderJSON.isAbsent(message["tool_calls"]), ProviderJSON.isAbsent(message["function_call"]),
              message["role"] == nil || message["role"] == .string("assistant")
        else { return result(.refusal) }
        guard let content = message["content"]?.stringValue, content.contains(where: { !$0.isWhitespace }),
              !ProviderJSON.answerTooDeep([content]), accepts(content)
        else { return result(.malformedResponse) }
        return result(.stop, texts: [content])
    }

    static func classify(
        status: Int, retryAfter: String?, body: String, openRouter: Bool
    ) -> AnalysisProviderErrorClassification {
        switch status {
        case 402:
            if let retry = retryAfter.flatMap(GeminiErrorClassifier.retryAfterSeconds) {
                return .init(transport: .retryable(status: status, retryAfterSeconds: retry), listener: .rateLimited)
            }
            return .init(transport: .quotaExhausted, listener: .billingOrQuota)
        case 403:
            return .init(transport: .rejected(status: status), listener: .requestRejected)
        case 408:
            return .init(transport: .timeout, listener: .timeout)
        case 503 where openRouter:
            return .init(transport: .rejected(status: status), listener: .noMatchingProvider)
        default:
            return OpenAIProviderErrors.classify(status: status, retryAfter: retryAfter, body: body)
        }
    }
}
