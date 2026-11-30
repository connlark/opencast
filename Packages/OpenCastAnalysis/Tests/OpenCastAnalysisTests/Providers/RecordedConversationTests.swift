import Foundation
@testable import OpenCastAnalysis
@testable import OpenCastAnalysisProviders
import Testing

@Suite("Recorded conversations")
struct RecordedConversationTests {
    static func padding(_ count: Int) -> JSONValue {
        .string(String(repeating: "s", count: max(count, 0)))
    }

    static func count(_ value: JSONValue?) -> Int {
        ProviderJSON.count(value).map { Int(clamping: $0) } ?? 0
    }

    static func geminiBody(_ reply: JSONValue) -> String {
        let parts = (reply["items"]?.arrayValue ?? []).map { item -> JSONValue in
            var members: [JSONMember]
            switch item["type"]?.stringValue {
            case "tool_call":
                var call: [JSONMember] = []
                if let id = item["id"] { call.append(JSONMember("id", id)) }
                call.append(JSONMember("name", item["name"] ?? .null))
                call.append(JSONMember("args", item["arguments"] ?? .object([])))
                members = [JSONMember("functionCall", .object(call))]
            case "model_text":
                members = [JSONMember("text", item["text"] ?? .null)]
            default:
                // `{"thought":true,"text":""}` is 26 bytes.
                return .object(["thought": .bool(true), "text": padding(count(item["length"]) - 26)])
            }
            if let length = item["signature_length"] { members.append(JSONMember("thoughtSignature", padding(count(length)))) }
            return .object(members)
        }
        let usage = reply["usage"]
        return JSONWriter.string(.object([
            "candidates": .array([.object([
                "content": .object(["role": .string("model"), "parts": .array(parts)]),
                "finishReason": reply["finish_reason"] ?? .null,
            ])]),
            "usageMetadata": .object([
                "promptTokenCount": usage?["input"] ?? .null,
                "candidatesTokenCount": .integer(count(usage?["output"]) - count(usage?["reasoning"])),
                "thoughtsTokenCount": usage?["reasoning"] ?? .null,
                "cachedContentTokenCount": usage?["cached"] ?? .null,
            ]),
        ]))
    }

    static func openAIBody(_ reply: JSONValue) -> String {
        let output = (reply["items"]?.arrayValue ?? []).map { item -> JSONValue in
            switch item["type"]?.stringValue {
            case "tool_call":
                return .object([
                    "type": .string("function_call"),
                    "call_id": item["id"] ?? .null,
                    "name": item["name"] ?? .null,
                    "arguments": .string(JSONWriter.string(item["arguments"] ?? .object([]))),
                    "status": .string("completed"),
                ])
            case "model_text":
                var members = [
                    JSONMember("type", .string("message")),
                    JSONMember("role", .string("assistant")),
                    JSONMember("status", .string("completed")),
                ]
                if let phase = item["phase"] { members.append(JSONMember("phase", phase)) }
                members.append(JSONMember("content", .array([.object(["type": .string("output_text"), "text": item["text"] ?? .null])])))
                return .object(members)
            default:
                // `{"type":"reasoning","encrypted_content":""}` is 43 bytes.
                return .object(["type": .string("reasoning"), "encrypted_content": padding(count(item["length"]) - 43)])
            }
        }
        let usage = reply["usage"]
        return JSONWriter.string(.object([
            "status": .string("completed"),
            "output": .array(output),
            "usage": .object([
                "input_tokens": usage?["input"] ?? .null,
                "input_tokens_details": .object(["cached_tokens": usage?["cached"] ?? .null, "cache_write_tokens": usage?["write"] ?? .null]),
                "output_tokens": usage?["output"] ?? .null,
                "output_tokens_details": .object(["reasoning_tokens": usage?["reasoning"] ?? .null]),
            ]),
        ]))
    }

    func replay(_ fixtureName: String, provider: AnalysisProvider) async throws {
        let fixture = try TestSupport.fixture("playlist-builder/\(fixtureName)")
        let turns = try #require(fixture["turns"]?.arrayValue)
        let modelID = try #require(fixture["model"]?.stringValue)
        let key = provider == .google ? ProviderTestKeys.google : ProviderTestKeys.openAI
        let client = ScriptedHTTPClient(turns.map { turn in
            let body = provider == .google ? Self.geminiBody(turn["reply"] ?? .null) : Self.openAIBody(turn["reply"] ?? .null)
            return .respond(AnalysisHTTPResponse(status: 200, body: Data(body.utf8)))
        })
        let transport = try ConversationTransportTests.transport(provider, client)
        var items: [ConversationItem] = []
        for (index, turn) in turns.enumerated() {
            let recorded = try #require(turn["request_items"]?.arrayValue)
            // What the engine added since the last reply: typed text and tool results.
            for added in recorded.dropFirst(items.count) {
                if added["type"]?.stringValue == "user_text" {
                    items.append(.userText(try #require(added["text"]?.stringValue)))
                } else {
                    items.append(.toolResult(ConversationToolResult(
                        callID: added["id"]?.stringValue,
                        name: added["name"]?.stringValue ?? "",
                        output: try #require(added["output"])
                    )))
                }
            }

            let reply = try await transport.send(ConversationTransportTests.turn(modelID, items, index: index))
            items += reply.items.map(ConversationItem.model)

            let sent = ConversationExchangeRecord.request(client.requests[index], provider: provider, key: key)
            #expect(sent["conversation"]?["items"] == .array(recorded))
            let usage = try #require(turn["reply"]?["usage"])
            #expect(reply.usage == ConversationUsage(
                input: UInt64(Self.count(usage["input"])),
                cached: UInt64(Self.count(usage["cached"])),
                write: UInt64(Self.count(usage["write"])),
                output: UInt64(Self.count(usage["output"])),
                reasoning: UInt64(Self.count(usage["reasoning"]))
            ))
        }
    }

    @Test("Gemini: a recorded session replays to the turns it sent, parallel calls and signatures in place")
    func gemini() async throws {
        try await replay("gemini-smoke.json", provider: .google)
    }

    @Test("OpenAI: a recorded session replays to the turns it sent, the reasoning item in place")
    func openAI() async throws {
        try await replay("openai-smoke.json", provider: .openai)
    }
}
