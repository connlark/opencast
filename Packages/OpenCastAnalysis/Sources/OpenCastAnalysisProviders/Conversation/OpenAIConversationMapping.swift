import OpenCastAnalysis

/// The Responses API with function tools and no stored state: every output item goes back as it
/// arrived and in order, and the instruction is the first `developer` item so it stays in the
/// cached prefix.
enum OpenAIConversationMapping {
    static func body(for request: ConversationTurnRequest) -> Result<JSONValue, ConversationMappingRefusal> {
        var input: [JSONValue] = [.object(["role": .string("developer"), "content": .string(request.instruction)])]
        for item in request.items {
            switch item {
            case .userText(let text):
                input.append(.object(["role": .string("user"), "content": .string(text)]))
            case .model(let model):
                input.append(model.verbatim.json)
            case .toolResult(let result):
                guard let callID = result.callID, case .object = result.output else { return .failure(.unmappable) }
                input.append(.object([
                    "type": .string("function_call_output"),
                    "call_id": .string(callID),
                    "output": .string(JSONWriter.string(result.output)),
                ]))
            }
        }
        var members = [
            JSONMember("model", .string(request.modelID)),
            JSONMember("input", .array(input)),
            JSONMember("tools", .array(request.tools.map(declaration))),
        ]
        if let thinking = request.thinking {
            members.append(JSONMember("reasoning", .object(["effort": .string(thinking)])))
        }
        members += [
            JSONMember("max_output_tokens", .integer(request.maxOutputTokens)),
            JSONMember("store", .bool(false)),
            JSONMember("service_tier", .string("default")),
        ]
        return .success(.object(members))
    }

    static func declaration(_ tool: ConversationToolDeclaration) -> JSONValue {
        .object([
            "type": .string("function"),
            "name": .string(tool.name),
            "description": .string(tool.description),
            "parameters": strictSchema(tool.parameters),
            "strict": .bool(true),
        ])
    }

    /// Strict function schemas list every property as required and close every object, so an
    /// optional property becomes a required one that may be null.
    static func strictSchema(_ schema: JSONValue) -> JSONValue {
        guard case .object(var members) = schema else { return schema }
        if let items = schema["items"] { set("items", strictSchema(items), in: &members) }
        guard case .object(let properties)? = schema["properties"] else { return .object(members) }
        let required = Set(schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        set("properties", .object(properties.map { property in
            let strict = strictSchema(property.value)
            return JSONMember(property.key, required.contains(property.key) ? strict : nullable(strict))
        }), in: &members)
        set("required", .array(properties.map { .string($0.key) }), in: &members)
        set("additionalProperties", .bool(false), in: &members)
        return .object(members)
    }

    static func nullable(_ schema: JSONValue) -> JSONValue {
        guard case .object(var members) = schema else { return schema }
        if case .string(let type)? = schema["type"] {
            set("type", .array([.string(type), .string("null")]), in: &members)
        }
        if case .array(let options)? = schema["enum"], !options.contains(.null) {
            set("enum", .array(options + [.null]), in: &members)
        }
        return .object(members)
    }

    private static func set(_ key: String, _ value: JSONValue, in members: inout [JSONMember]) {
        if let index = members.firstIndex(where: { $0.key == key }) {
            members[index].value = value
        } else {
            members.append(JSONMember(key, value))
        }
    }

    static func reply(fromBody text: String) -> ConversationInterpretation {
        guard !ProviderJSON.refusesBody(text), let root = ProviderJSON.parse(text), case .object = root else {
            return .failed(.malformedAnswer)
        }
        let usage = OpenAIResponsesMapping.billedUsage(root["usage"])
            ?? ProviderJSON.count(root["usage"]?["input_tokens"]).map { AnalysisBilledUsage(input: $0, cached: 0, write: 0, output: 0, reasoning: 0) }
        guard let status = root["status"]?.stringValue else { return .failed(.malformedAnswer, usage: usage) }
        func ended(_ reason: AnalysisFinishReason) -> ConversationInterpretation {
            .failed(failure(for: reason), finishReason: reason, usage: usage)
        }
        let hasError = !ProviderJSON.isAbsent(root["error"])
        guard status == "completed", !hasError, ProviderJSON.isAbsent(root["incomplete_details"]) else {
            return ended(OpenAIResponsesMapping.responseEnding(
                status: status,
                incompleteReason: root["incomplete_details"]?["reason"]?.stringValue,
                hasError: hasError
            ))
        }
        guard let output = root["output"]?.arrayValue else { return ended(.malformedResponse) }
        var items: [ConversationModelItem] = []
        for item in output {
            guard case .object = item, item.roundTrips, let type = item["type"]?.stringValue else { return ended(.malformedResponse) }
            guard item.numbersAreExact else { return .failed(.malformedToolCall, usage: usage) }
            if !ProviderJSON.isAbsent(item["status"]) {
                guard let itemStatus = item["status"]?.stringValue else { return ended(.malformedResponse) }
                guard itemStatus == "completed" else { return ended(OpenAIResponsesMapping.itemEnding(itemStatus)) }
            }
            let content: ConversationModelItem.Content
            switch type {
            case "message":
                guard let parts = item["content"]?.arrayValue else { return ended(.malformedResponse) }
                var texts: [String] = []
                for part in parts {
                    switch part["type"]?.stringValue {
                    case "output_text":
                        guard let partText = part["text"]?.stringValue else { return ended(.malformedResponse) }
                        texts.append(partText)
                    case "refusal":
                        return ended(.refusal)
                    default:
                        return ended(.malformedResponse)
                    }
                }
                content = .text(texts.joined())
            case "function_call":
                guard let callID = item["call_id"]?.stringValue, let name = item["name"]?.stringValue,
                      let arguments = item["arguments"]?.stringValue
                else {
                    return ended(.malformedResponse)
                }
                let parsed = ProviderJSON.refusesBody(arguments) ? nil : ProviderJSON.parse(arguments)
                content = .toolCall(ConversationToolCall(
                    id: callID,
                    name: name,
                    arguments: parsed?.objectMembers == nil ? .null : parsed ?? .null
                ))
            default:
                content = .opaque
            }
            items.append(ConversationModelItem(content, verbatim: ConversationProviderItem(item)))
        }
        return ConversationInterpretation(items: items, failure: nil, finishReason: .stop, usage: usage)
    }

    static func failure(for reason: AnalysisFinishReason) -> ConversationFailure {
        switch reason {
        case .maxTokens: .outputLimit
        case .refusal, .contentFilter: .refused
        default: .malformedAnswer
        }
    }
}
