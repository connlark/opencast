import OpenCastAnalysis

/// `generateContent` with function declarations. A model turn goes back part for part as it
/// arrived, and every result of a step goes in one `user` turn after all of that step's calls.
enum GeminiConversationMapping {
    static func body(for request: ConversationTurnRequest) -> Result<JSONValue, ConversationMappingRefusal> {
        guard hasRequiredSignatures(request.items) else { return .failure(.missingSignature) }
        var contents: [JSONValue] = []
        var parts: [JSONValue] = []
        var role: String?
        func close() {
            if let role, !parts.isEmpty {
                contents.append(.object([JSONMember("role", .string(role)), JSONMember("parts", .array(parts))]))
            }
            parts = []
            role = nil
        }
        // Results and typed text are both `user` parts, and one content may not mix them.
        var holdsResults = false
        for item in request.items {
            switch item {
            case .userText(let text):
                close()
                role = "user"
                holdsResults = false
                parts = [.object(["text": .string(text)])]
            case .model(let model):
                if role != "model" { close() }
                role = "model"
                parts.append(model.verbatim.json)
            case .toolResult(let result):
                guard case .object = result.output else { return .failure(.unmappable) }
                if role != "user" || !holdsResults { close() }
                role = "user"
                holdsResults = true
                var response: [JSONMember] = []
                if let id = result.callID { response.append(JSONMember("id", .string(id))) }
                response.append(JSONMember("name", .string(result.name)))
                response.append(JSONMember("response", result.output))
                parts.append(.object(["functionResponse": .object(response)]))
            }
        }
        close()
        var generation = [JSONMember("maxOutputTokens", .integer(request.maxOutputTokens))]
        if let thinking = request.thinking {
            generation.append(JSONMember("thinkingConfig", .object(["thinkingLevel": .string(thinking)])))
        }
        return .success(.object([
            JSONMember("systemInstruction", .object(["parts": .array([.object(["text": .string(request.instruction)])])])),
            JSONMember("tools", .array([.object(["functionDeclarations": .array(request.tools.map(declaration))])])),
            JSONMember("contents", .array(contents)),
            JSONMember("generationConfig", .object(generation)),
            JSONMember("store", .bool(false)),
        ]))
    }

    static func declaration(_ tool: ConversationToolDeclaration) -> JSONValue {
        .object([
            "name": .string(tool.name),
            "description": .string(tool.description),
            "parametersJsonSchema": tool.parameters,
        ])
    }

    /// Google checks only the turn in progress, which starts at the last typed text: in each of
    /// its steps the first call must carry the signature it arrived with.
    static func hasRequiredSignatures(_ items: [ConversationItem]) -> Bool {
        let start = items.lastIndex { if case .userText = $0 { true } else { false } } ?? items.startIndex
        var stepHasCall = false
        for item in items[start...] {
            guard case .model(let model) = item else {
                stepHasCall = false
                continue
            }
            guard case .toolCall = model.content, !stepHasCall else { continue }
            stepHasCall = true
            guard let signature = model.verbatim.json["thoughtSignature"]?.stringValue, !signature.isEmpty else { return false }
        }
        return true
    }

    /// Google's refusal of a turn whose call lost its signature, as its documentation words it.
    static func namesMissingSignature(_ errorBody: String) -> Bool {
        guard !ProviderJSON.refusesBody(errorBody),
              let message = ProviderJSON.parse(errorBody)?["error"]?["message"]?.stringValue
        else {
            return false
        }
        let lowered = ProviderJSON.lowercasedASCII(message)
        return lowered.contains("thought_signature") || lowered.contains("thought signature")
    }

    static func reply(fromBody text: String) -> ConversationInterpretation {
        guard !ProviderJSON.refusesBody(text), let root = ProviderJSON.parse(text), case .object = root else {
            return .failed(.malformedAnswer)
        }
        let usage = usage(root["usageMetadata"])
        let candidates = root["candidates"]?.arrayValue ?? []
        guard candidates.count == 1, case .object = candidates[0] else {
            let blocked = candidates.isEmpty && !ProviderJSON.isAbsent(root["promptFeedback"]?["blockReason"])
            return .failed(blocked ? .refused : .malformedAnswer, usage: usage)
        }
        let finishReason = AnalysisFinishReason.gemini(candidates[0]["finishReason"]?.stringValue)
        if let failure = failure(for: finishReason) {
            return .failed(failure, finishReason: finishReason ?? .malformedResponse, usage: usage)
        }
        var items: [ConversationModelItem] = []
        for part in candidates[0]["content"]?["parts"]?.arrayValue ?? [] {
            guard case .object = part, part.roundTrips else { return .failed(.malformedAnswer, usage: usage) }
            guard part.numbersAreExact else { return .failed(.malformedToolCall, usage: usage) }
            items.append(ConversationModelItem(content(of: part), verbatim: ConversationProviderItem(part)))
        }
        return ConversationInterpretation(items: items, failure: nil, finishReason: finishReason, usage: usage)
    }

    static func content(of part: JSONValue) -> ConversationModelItem.Content {
        if let call = part["functionCall"], let name = call["name"]?.stringValue {
            let arguments = call["args"] ?? .object([])
            return .toolCall(ConversationToolCall(
                id: call["id"]?.stringValue,
                name: name,
                arguments: arguments.objectMembers == nil ? .null : arguments
            ))
        }
        if let text = part["text"]?.stringValue, part["thought"] != .bool(true) {
            return .text(text)
        }
        return .opaque
    }

    static func failure(for finishReason: AnalysisFinishReason?) -> ConversationFailure? {
        switch finishReason {
        case .stop?:
            nil
        case .maxTokens?:
            .outputLimit
        case .malformedFunctionCall?, .unexpectedToolCall?, .tooManyToolCalls?:
            .malformedToolCall
        case .missingThoughtSignature?:
            .missingSignature
        case .safety?, .recitation?, .language?, .blocklist?, .prohibitedContent?, .spii?, .imageSafety?,
             .imageProhibitedContent?, .imageRecitation?, .refusal?, .contentFilter?:
            .refused
        case nil, .imageOther?, .noImage?, .escalation?, .pupLimitedDisabled?, .continuation?, .unspecified?, .other?,
             .incomplete?, .failed?, .malformedResponse?:
            .malformedAnswer
        }
    }

    /// Google leaves out a count that is zero, so a missing output count still keeps the input's.
    static func usage(_ metadata: JSONValue?) -> AnalysisBilledUsage? {
        guard let metadata, let prompt = ProviderJSON.count(metadata["promptTokenCount"]) else { return nil }
        let candidates = ProviderJSON.count(metadata["candidatesTokenCount"]) ?? 0
        let thoughts = ProviderJSON.count(metadata["thoughtsTokenCount"]) ?? 0
        return AnalysisBilledUsage(
            input: prompt,
            cached: ProviderJSON.count(metadata["cachedContentTokenCount"]) ?? 0,
            write: 0,
            output: ProviderJSON.saturatingAdd(candidates, thoughts),
            reasoning: thoughts
        )
    }
}
