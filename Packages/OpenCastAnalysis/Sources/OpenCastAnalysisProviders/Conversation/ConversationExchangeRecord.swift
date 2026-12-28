import CryptoKit
import Foundation
import OpenCastAnalysis

/// What a recorder may keep of a conversation exchange. Reasoning state the provider signs or
/// encrypts is never written, only a marker with its length. Every string is verified alone, so
/// a chance match with a key fragment costs that string and not the file.
public enum ConversationExchangeRecord {
    public static func request(_ request: AnalysisHTTPRequest, provider: AnalysisProvider, key: AnalysisProviderKey) -> JSONValue {
        guard provider != .custom else { return AnalysisExchangeRecord.placeholder("unsupported_provider") }
        var members = [JSONMember("kind", .string(AnalysisExchangeRecord.kind(of: request).rawValue))]
        guard let body = request.body else { return .object(members) }
        members.append(JSONMember("body_bytes", .integer(body.count)))
        guard case .value(let json) = BoundedJSON.parse(String(decoding: body, as: UTF8.self), maximumDepth: ProviderJSON.maximumDepth),
              case .object = json
        else {
            members.append(JSONMember("conversation", AnalysisExchangeRecord.placeholder("not_json")))
            return .object(members)
        }
        let conversation = provider == .google ? geminiRequest(json) : openAIRequest(json)
        members.append(JSONMember("conversation", verified(.object(conversation), verifier: key.verifier)))
        return .object(members)
    }

    public static func response(_ response: AnalysisHTTPResponse, provider: AnalysisProvider, key: AnalysisProviderKey) -> JSONValue {
        guard provider != .custom else { return AnalysisExchangeRecord.placeholder("unsupported_provider") }
        var members = [JSONMember("status", .integer(response.status))]
        if let contentType = response.contentType { members.append(JSONMember("content_type", .string(contentType))) }
        if let seconds = response.retryAfterSeconds { members.append(JSONMember("retry_after_s", .integer(seconds))) }
        guard let text = String(validating: response.body, as: UTF8.self) else {
            members.append(JSONMember("body", .string("not_utf8")))
            return .object(members)
        }
        guard (200..<300).contains(response.status) else {
            if provider == .google, response.status == 400, GeminiConversationMapping.namesMissingSignature(text) {
                members.append(JSONMember("failure", .string(ConversationFailure.missingSignature.rawValue)))
            } else {
                members += AnalysisExchangeRecord.errorFields(text, status: response.status, retryAfter: response.retryAfter, provider: provider)
            }
            return .object(members)
        }
        let reply = provider == .google ? GeminiConversationMapping.reply(fromBody: text) : OpenAIConversationMapping.reply(fromBody: text)
        var conversation = [
            JSONMember("items", .array(reply.items.map { item(provider, $0.verbatim.json) })),
            JSONMember("finish_reason", .string((reply.finishReason ?? .malformedResponse).rawValue)),
        ]
        if let failure = reply.failure { conversation.append(JSONMember("failure", .string(failure.rawValue))) }
        if let usage = reply.usage {
            conversation.append(JSONMember("usage", .object([
                JSONMember("input", .number(.unsigned(usage.input))),
                JSONMember("cached", .number(.unsigned(usage.cached))),
                JSONMember("write", .number(.unsigned(usage.write))),
                JSONMember("output", .number(.unsigned(usage.output))),
                JSONMember("reasoning", .number(.unsigned(usage.reasoning))),
            ])))
        }
        members.append(JSONMember("conversation", verified(.object(conversation), verifier: key.verifier)))
        return .object(members)
    }

    /// Each string and each member name on its own: a hit becomes a placeholder in its place.
    public static func verified(_ value: JSONValue, verifier: SecretVerifier) -> JSONValue {
        switch value {
        case .string(let text):
            return AnalysisExchangeRecord.verified(text, verifier: verifier)
        case .array(let values):
            return .array(values.map { verified($0, verifier: verifier) })
        case .object(let members):
            return .object(members.map { member in
                let name = verifier.verifyRecordedText(member.key) == .clean ? member.key : "redacted_name"
                return JSONMember(name, verified(member.value, verifier: verifier))
            })
        case .null, .bool, .number, .unpairedSurrogateString, .unrepresentableNumber, .tooDeepContainer:
            return value
        }
    }

    // MARK: Requests

    static func geminiRequest(_ body: JSONValue) -> [JSONMember] {
        var members = envelope(
            instruction: body["systemInstruction"]?["parts"]?.arrayValue?.first?["text"]?.stringValue,
            tools: (body["tools"]?.arrayValue ?? []).flatMap { $0["functionDeclarations"]?.arrayValue ?? [] },
            thinking: body["generationConfig"]?["thinkingConfig"]?["thinkingLevel"],
            maxOutputTokens: body["generationConfig"]?["maxOutputTokens"],
            store: body["store"]
        )
        var items: [JSONValue] = []
        for content in body["contents"]?.arrayValue ?? [] {
            let fromModel = content["role"]?.stringValue == "model"
            for part in content["parts"]?.arrayValue ?? [] {
                if fromModel {
                    items.append(item(.google, part))
                } else if let result = part["functionResponse"] {
                    var fields = [JSONMember("type", .string("tool_result"))]
                    if let id = result["id"] { fields.append(JSONMember("id", id)) }
                    fields.append(JSONMember("name", result["name"] ?? .null))
                    fields.append(JSONMember("output", result["response"] ?? .null))
                    items.append(.object(fields))
                } else if let text = part["text"] {
                    items.append(.object(["type": .string("user_text"), "text": text]))
                } else {
                    items.append(opaque(part))
                }
            }
        }
        members.append(JSONMember("items", .array(items)))
        return members
    }

    static func openAIRequest(_ body: JSONValue) -> [JSONMember] {
        let input = body["input"]?.arrayValue ?? []
        var members = envelope(
            instruction: input.first { $0["role"]?.stringValue == "developer" }?["content"]?.stringValue,
            tools: body["tools"]?.arrayValue ?? [],
            thinking: body["reasoning"]?["effort"],
            maxOutputTokens: body["max_output_tokens"],
            store: body["store"]
        )
        var items: [JSONValue] = []
        for entry in input {
            switch (entry["type"]?.stringValue, entry["role"]?.stringValue) {
            case (nil, "developer"?):
                continue
            case (nil, "user"?):
                items.append(.object(["type": .string("user_text"), "text": entry["content"] ?? .null]))
            case ("function_call_output"?, _):
                let output = entry["output"]?.stringValue.flatMap(ProviderJSON.parse) ?? entry["output"] ?? .null
                items.append(.object([
                    "type": .string("tool_result"),
                    "id": entry["call_id"] ?? .null,
                    "output": output,
                ]))
            default:
                items.append(item(.openai, entry))
            }
        }
        members.append(JSONMember("items", .array(items)))
        return members
    }

    /// The instruction and the declarations repeat on every turn and are data the caller already
    /// holds, so a digest stands for each.
    private static func envelope(
        instruction: String?,
        tools: [JSONValue],
        thinking: JSONValue?,
        maxOutputTokens: JSONValue?,
        store: JSONValue?
    ) -> [JSONMember] {
        var members: [JSONMember] = []
        if let instruction {
            members.append(JSONMember("instruction", .object([
                "characters": .integer(instruction.count),
                "sha256": .string(digest(instruction)),
            ])))
        }
        members.append(JSONMember("tools", .array(tools.map { $0["name"] ?? .null })))
        members.append(JSONMember("tools_sha256", .string(digest(JSONWriter.string(.array(tools))))))
        if let thinking { members.append(JSONMember("thinking", thinking)) }
        if let maxOutputTokens { members.append(JSONMember("max_output_tokens", maxOutputTokens)) }
        if let store { members.append(JSONMember("store", store)) }
        return members
    }

    // MARK: Model items

    /// One Gemini part of a model turn, or one OpenAI output item.
    static func item(_ provider: AnalysisProvider, _ json: JSONValue) -> JSONValue {
        switch provider {
        case .custom:
            return opaque(json)
        case .google:
            var fields: [JSONMember]
            if let call = json["functionCall"] {
                fields = [JSONMember("type", .string("tool_call"))]
                if let id = call["id"] { fields.append(JSONMember("id", id)) }
                fields.append(JSONMember("name", call["name"] ?? .null))
                fields.append(JSONMember("arguments", call["args"] ?? .object([])))
            } else if let text = json["text"], json["thought"] != .bool(true) {
                fields = [JSONMember("type", .string("model_text")), JSONMember("text", text)]
            } else {
                return opaque(json)
            }
            if let signature = json["thoughtSignature"]?.stringValue {
                fields.append(JSONMember("signature_length", .integer(signature.utf8.count)))
            }
            return .object(fields)
        case .openai:
            switch json["type"]?.stringValue {
            case "message":
                let texts = (json["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }
                var fields = [JSONMember("type", .string("model_text")), JSONMember("text", .string(texts.joined()))]
                if let phase = json["phase"]?.stringValue {
                    fields.append(JSONMember("phase", .string(["commentary", "final_answer"].contains(phase) ? phase : "other")))
                }
                return .object(fields)
            case "function_call":
                let arguments = json["arguments"]?.stringValue.flatMap(ProviderJSON.parse) ?? json["arguments"] ?? .null
                return .object([
                    "type": .string("tool_call"),
                    "id": json["call_id"] ?? .null,
                    "name": json["name"] ?? .null,
                    "arguments": arguments,
                ])
            default:
                return opaque(json)
            }
        }
    }

    static func opaque(_ json: JSONValue) -> JSONValue {
        .object(["type": .string("opaque"), "length": .integer(JSONWriter.byteCount(json))])
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }
}
