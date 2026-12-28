import CryptoKit
import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders

nonisolated enum AnalysisUITestConversationScript {
    private static let thoughtSignature = "c2NyaXB0ZWQtdGhvdWdodC1zaWduYXR1cmU="

    /// One provider reply: an optional line of text, then the calls. `arguments` is a JSON object as text.
    static func reply(
        provider: AnalysisProvider,
        text: String? = nil,
        calls: [(name: String, arguments: String)] = [],
        inputTokens: Int = 100,
        outputTokens: Int = 10
    ) -> AnalysisHTTPResponse {
        let body = switch provider {
        case .google: geminiBody(text: text, calls: calls, inputTokens: inputTokens, outputTokens: outputTokens)
        case .openai: openAIBody(text: text, calls: calls, inputTokens: inputTokens, outputTokens: outputTokens)
        case .custom: JSONValue.object([:])
        }
        return response(body)
    }

    /// What the Google tier probe gets from a key that is not on the free tier.
    static var tierProbeAccepted: AnalysisHTTPResponse {
        reply(provider: .google, text: "OK", inputTokens: 8, outputTokens: 1)
    }

    /// Google's refusal of a free-tier key, as the tier probe and a conversation turn both get it.
    static var tierProbeFreeTier: AnalysisHTTPResponse {
        let metric = "generativelanguage.googleapis.com/generate_content_free_tier_requests"
        return response(.object([
            "error": .object([
                "code": .integer(429),
                "message": .string("You exceeded your current quota. Quota exceeded for metric: \(metric), limit: 0"),
                "status": .string("RESOURCE_EXHAUSTED"),
                "details": .array([.object([
                    "@type": .string("type.googleapis.com/google.rpc.QuotaFailure"),
                    "violations": .array([.object([
                        "quotaMetric": .string(metric),
                        "quotaId": .string("GenerateRequestsPerDayPerProjectPerModel-FreeTier"),
                    ])]),
                ])]),
            ]),
        ]), status: 429)
    }

    private static func geminiBody(
        text: String?,
        calls: [(name: String, arguments: String)],
        inputTokens: Int,
        outputTokens: Int
    ) -> JSONValue {
        var parts: [JSONValue] = []
        if let text { parts.append(.object(["text": .string(text)])) }
        for (index, call) in calls.enumerated() {
            let arguments = (try? JSONParser.parse(call.arguments)) ?? .string(call.arguments)
            var members = [JSONMember("functionCall", .object([
                "id": .string(callID(call, at: index)),
                "name": .string(call.name),
                "args": arguments,
            ]))]
            // As Google sends a step: only its first call is signed, and the next turn needs that signature.
            if index == 0 { members.append(JSONMember("thoughtSignature", .string(thoughtSignature))) }
            parts.append(.object(members))
        }
        return .object([
            "candidates": .array([.object([
                "content": .object(["role": .string("model"), "parts": .array(parts)]),
                "finishReason": .string("STOP"),
            ])]),
            "usageMetadata": .object([
                "promptTokenCount": .integer(inputTokens),
                "candidatesTokenCount": .integer(outputTokens),
                "totalTokenCount": .integer(inputTokens + outputTokens),
            ]),
        ])
    }

    private static func openAIBody(
        text: String?,
        calls: [(name: String, arguments: String)],
        inputTokens: Int,
        outputTokens: Int
    ) -> JSONValue {
        var output: [JSONValue] = []
        if let text {
            output.append(.object([
                "type": .string("message"),
                "role": .string("assistant"),
                "status": .string("completed"),
                "content": .array([.object(["type": .string("output_text"), "text": .string(text)])]),
            ]))
        }
        for (index, call) in calls.enumerated() {
            output.append(.object([
                "type": .string("function_call"),
                "call_id": .string(callID(call, at: index)),
                "name": .string(call.name),
                "arguments": .string(call.arguments),
                "status": .string("completed"),
            ]))
        }
        return .object([
            "status": .string("completed"),
            "output": .array(output),
            "usage": .object([
                "input_tokens": .integer(inputTokens),
                "input_tokens_details": .object(["cached_tokens": .integer(0)]),
                "output_tokens": .integer(outputTokens),
                "output_tokens_details": .object(["reasoning_tokens": .integer(0)]),
                "total_tokens": .integer(inputTokens + outputTokens),
            ]),
        ])
    }

    /// A digest of the call, so a script built twice sends the same request bytes.
    private static func callID(_ call: (name: String, arguments: String), at index: Int) -> String {
        let digest = SHA256.hash(data: Data("\(index)\u{0}\(call.name)\u{0}\(call.arguments)".utf8))
        return "call_" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func response(_ body: JSONValue, status: Int = 200) -> AnalysisHTTPResponse {
        AnalysisHTTPResponse(status: status, contentType: "application/json", body: Data(JSONWriter.string(body).utf8))
    }
}
