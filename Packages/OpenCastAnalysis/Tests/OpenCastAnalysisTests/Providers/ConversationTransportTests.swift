import Foundation
@testable import OpenCastAnalysis
@testable import OpenCastAnalysisProviders
import Synchronization
import Testing

@Suite("Conversation transport")
struct ConversationTransportTests {
    static let tools = [
        ConversationToolDeclaration(
            name: "list_shows",
            description: "Lists shows.",
            parameters: try! JSONParser.parse(#"{"type":"object","properties":{"cursor":{"type":"string"}},"additionalProperties":false}"#)
        ),
        ConversationToolDeclaration(
            name: "search_episodes",
            description: "Finds episodes.",
            parameters: try! JSONParser.parse(
                #"{"type":"object","properties":{"query":{"type":"string"},"state":{"type":"string","enum":["any","played"]}},"required":["query"],"additionalProperties":false}"#
            )
        ),
    ]

    static func turn(_ modelID: String, _ items: [ConversationItem], index: Int) -> ConversationTurnRequest {
        ConversationTurnRequest(
            modelID: modelID,
            thinking: "medium",
            maxOutputTokens: 4096,
            timeoutSeconds: 120,
            instruction: "Build playlists.",
            tools: tools,
            items: items,
            turnIndex: index,
            sendIndex: 0
        )
    }

    static func transport(
        _ provider: AnalysisProvider,
        _ client: ScriptedHTTPClient,
        sink: CollectingLogSink? = nil,
        preDispatch: @escaping AnalysisPreDispatchCheck = { nil }
    ) throws -> AnalysisConversationTransport {
        try AnalysisConversationTransport(
            provider: provider,
            endpoint: provider == .google ? ProviderTestSupport.googleEndpoint : ProviderTestSupport.openAIEndpoint,
            key: provider == .google ? ProviderTestKeys.google : ProviderTestKeys.openAI,
            preDispatch: preDispatch,
            client: client,
            logger: RedactingLogger(subsystem: nil, sink: sink),
            clock: AnalysisFrozenClock()
        )
    }

    static func body(_ request: AnalysisHTTPRequest?) -> String? {
        request?.body.map { String(decoding: $0, as: UTF8.self) }
    }

    static func answered(_ body: String) -> ScriptedHTTPClient.Step {
        .respond(AnalysisHTTPResponse(status: 200, body: Data(body.utf8)))
    }

    static func failure(_ transport: AnalysisConversationTransport, _ request: ConversationTurnRequest) async -> ConversationTurnError? {
        do {
            _ = try await transport.send(request)
            return nil
        } catch {
            return error
        }
    }

    // MARK: Gemini

    static let geminiHead = #"{"systemInstruction":{"parts":[{"text":"Build playlists."}]},"tools":[{"functionDeclarations":[{"name":"list_shows","description":"Lists shows.","parametersJsonSchema":{"type":"object","properties":{"cursor":{"type":"string"}},"additionalProperties":false}},{"name":"search_episodes","description":"Finds episodes.","parametersJsonSchema":{"type":"object","properties":{"query":{"type":"string"},"state":{"type":"string","enum":["any","played"]}},"required":["query"],"additionalProperties":false}}]}],"contents":[{"role":"user","parts":[{"text":"volcano episodes"}]}"#
    static let geminiTail = #"],"generationConfig":{"maxOutputTokens":4096,"thinkingConfig":{"thinkingLevel":"medium"}},"store":false}"#
    static let geminiModelParts = #"{"functionCall":{"id":"fc-a","name":"list_shows","args":{}},"thoughtSignature":"c2lnLWE="},{"functionCall":{"id":"fc-b","name":"search_episodes","args":{"query":"volcano"}}}"#
    static let geminiReply = #"{"candidates":[{"content":{"role":"model","parts":["# + geminiModelParts
        + #"]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":900,"candidatesTokenCount":40,"thoughtsTokenCount":120,"cachedContentTokenCount":300,"totalTokenCount":1060}}"#

    @Test("Gemini: a model turn goes back part for part with its signature, and every result follows in one user turn")
    func geminiRoundTrip() async throws {
        let client = ScriptedHTTPClient([Self.answered(Self.geminiReply), Self.answered(Self.geminiReply)])
        let sink = CollectingLogSink()
        let transport = try Self.transport(.google, client, sink: sink)
        var items: [ConversationItem] = [.userText("volcano episodes")]

        let reply = try await transport.send(Self.turn("gemini-4-hydrogen", items, index: 0))

        #expect(client.requests[0].url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-4-hydrogen:generateContent")
        #expect(Self.body(client.requests[0]) == Self.geminiHead + Self.geminiTail)
        #expect(reply.items.map(\.content) == [
            .toolCall(ConversationToolCall(id: "fc-a", name: "list_shows", arguments: .object([]))),
            .toolCall(ConversationToolCall(id: "fc-b", name: "search_episodes", arguments: .object(["query": .string("volcano")]))),
        ])
        #expect(reply.usage == ConversationUsage(input: 900, cached: 300, write: 0, output: 160, reasoning: 120))

        items += reply.items.map(ConversationItem.model)
        items.append(.toolResult(ConversationToolResult(callID: "fc-a", name: "list_shows", output: .object(["rows": .array([])]))))
        items.append(.toolResult(ConversationToolResult(
            callID: "fc-b",
            name: "search_episodes",
            output: .object(["rows": .array([]), "total": .integer(0)])
        )))
        _ = try await transport.send(Self.turn("gemini-4-hydrogen", items, index: 1))

        #expect(Self.body(client.requests[1]) == Self.geminiHead
            + #",{"role":"model","parts":["# + Self.geminiModelParts + #"]}"#
            + #",{"role":"user","parts":[{"functionResponse":{"id":"fc-a","name":"list_shows","response":{"rows":[]}}},{"functionResponse":{"id":"fc-b","name":"search_episodes","response":{"rows":[],"total":0}}}]}"#
            + Self.geminiTail)
        #expect(sink.all.count == 2)
        #expect(!sink.all.contains { $0.contains("c2lnLWE=") })
    }

    @Test("Gemini: a turn whose first call lost its signature is refused before it is sent")
    func geminiMissingSignature() async throws {
        let unsigned = Self.geminiReply.replacing(#","thoughtSignature":"c2lnLWE=""#, with: "")
        let client = ScriptedHTTPClient([Self.answered(unsigned), Self.answered(Self.geminiReply)])
        let transport = try Self.transport(.google, client)
        var items: [ConversationItem] = [.userText("volcano episodes")]
        items += try await transport.send(Self.turn("gemini-4-hydrogen", items, index: 0)).items.map(ConversationItem.model)
        items.append(.toolResult(ConversationToolResult(callID: "fc-a", name: "list_shows", output: .object([]))))
        items.append(.toolResult(ConversationToolResult(callID: "fc-b", name: "search_episodes", output: .object([]))))

        let error = await Self.failure(transport, Self.turn("gemini-4-hydrogen", items, index: 1))

        #expect(error == ConversationTurnError(.missingSignature))
        #expect(client.requests.count == 1)
    }

    @Test("Gemini: an answer that names the free tier fails the turn as the free tier, however Google rates it")
    func geminiFreeTier() async throws {
        let body = #"{"error":{"code":429,"message":"quota","status":"RESOURCE_EXHAUSTED","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaMetric":"generativelanguage.googleapis.com/generate_content_free_tier_requests","quotaId":"GenerateRequestsPerMinutePerProjectPerModel-FreeTier"}]},{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"7s"}]}}"#
        let client = ScriptedHTTPClient([.respond(AnalysisHTTPResponse(status: 429, body: Data(body.utf8)))])
        let transport = try Self.transport(.google, client)

        let error = await Self.failure(transport, Self.turn("gemini-4-hydrogen", [.userText("volcano episodes")], index: 0))

        #expect(error?.failure == .freeTier)
    }

    // MARK: OpenAI

    static let openAIHead = #"{"model":"gpt-6.1-sol","input":[{"role":"developer","content":"Build playlists."},{"role":"user","content":"volcano episodes"}"#
    static let openAITail = #"],"tools":[{"type":"function","name":"list_shows","description":"Lists shows.","parameters":{"type":"object","properties":{"cursor":{"type":["string","null"]}},"additionalProperties":false,"required":["cursor"]},"strict":true},{"type":"function","name":"search_episodes","description":"Finds episodes.","parameters":{"type":"object","properties":{"query":{"type":"string"},"state":{"type":["string","null"],"enum":["any","played",null]}},"required":["query","state"],"additionalProperties":false},"strict":true}],"reasoning":{"effort":"medium"},"max_output_tokens":4096,"store":false,"service_tier":"default"}"#
    static let openAIOutput = #"{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"ZW5jLTE="},{"type":"message","id":"msg_1","status":"completed","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"Looking through your shows.","annotations":[]}]},{"type":"function_call","id":"fc_1","call_id":"call_1","name":"search_episodes","arguments":"{\"query\":\"volcano\",\"state\":null}","status":"completed"}"#
    static let openAIReply = #"{"id":"resp_1","status":"completed","output":["# + openAIOutput
        + #"],"usage":{"input_tokens":700,"input_tokens_details":{"cached_tokens":100,"cache_write_tokens":600},"output_tokens":150,"output_tokens_details":{"reasoning_tokens":90}}}"#

    @Test("OpenAI: every output item goes back unedited and in order, encrypted reasoning included")
    func openAIRoundTrip() async throws {
        let client = ScriptedHTTPClient([Self.answered(Self.openAIReply), Self.answered(Self.openAIReply)])
        let sink = CollectingLogSink()
        let transport = try Self.transport(.openai, client, sink: sink)
        var items: [ConversationItem] = [.userText("volcano episodes")]

        let reply = try await transport.send(Self.turn("gpt-6.1-sol", items, index: 0))

        #expect(client.requests[0].url.absoluteString == "https://api.openai.com/v1/responses")
        #expect(Self.body(client.requests[0]) == Self.openAIHead + Self.openAITail)
        #expect(reply.items.map(\.content) == [
            .opaque,
            .text("Looking through your shows."),
            .toolCall(ConversationToolCall(
                id: "call_1",
                name: "search_episodes",
                arguments: .object(["query": .string("volcano"), "state": .null])
            )),
        ])
        #expect(reply.usage == ConversationUsage(input: 700, cached: 100, write: 600, output: 150, reasoning: 90))

        items += reply.items.map(ConversationItem.model)
        items.append(.toolResult(ConversationToolResult(
            callID: "call_1",
            name: "search_episodes",
            output: .object(["rows": .array([]), "total": .integer(0)])
        )))
        _ = try await transport.send(Self.turn("gpt-6.1-sol", items, index: 1))

        #expect(Self.body(client.requests[1]) == Self.openAIHead + "," + Self.openAIOutput
            + #",{"type":"function_call_output","call_id":"call_1","output":"{\"rows\":[],\"total\":0}"}"#
            + Self.openAITail)
        #expect(sink.all.count == 2)
        #expect(!sink.all.contains { $0.contains("ZW5jLTE=") })
    }

    @Test("A key removed between turns refuses the next send before it leaves")
    func keyRemovedBetweenTurns() async throws {
        let client = ScriptedHTTPClient([Self.answered(Self.openAIReply), Self.answered(Self.openAIReply)])
        let removed = Mutex(false)
        let transport = try Self.transport(.openai, client, preDispatch: {
            removed.withLock { $0 } ? AnalysisProviderErrorClassification(transport: .rejected(status: 0), listener: .keyRequired) : nil
        })
        let request = Self.turn("gpt-6.1-sol", [.userText("volcano episodes")], index: 0)
        _ = try await transport.send(request)
        removed.withLock { $0 = true }

        let error = await Self.failure(transport, request)

        #expect(error == ConversationTurnError(.keyRequired))
        #expect(client.requests.count == 1)
    }

    // MARK: Recording

    @Test("A recorded turn names every item and holds no reasoning state, only its length")
    func recordedProjection() async throws {
        let client = ScriptedHTTPClient([Self.answered(Self.openAIReply), Self.answered(Self.openAIReply)])
        let transport = try Self.transport(.openai, client)
        var items: [ConversationItem] = [.userText("volcano episodes")]
        items += try await transport.send(Self.turn("gpt-6.1-sol", items, index: 0)).items.map(ConversationItem.model)
        items.append(.toolResult(ConversationToolResult(callID: "call_1", name: "search_episodes", output: .object(["rows": .array([])]))))
        _ = try await transport.send(Self.turn("gpt-6.1-sol", items, index: 1))

        let request = ConversationExchangeRecord.request(client.requests[1], provider: .openai, key: ProviderTestKeys.openAI)
        let response = ConversationExchangeRecord.response(
            AnalysisHTTPResponse(status: 200, body: Data(Self.geminiReply.utf8)),
            provider: .google,
            key: ProviderTestKeys.google
        )

        #expect(request["conversation"]?["items"].map(JSONWriter.string)
            == #"[{"type":"user_text","text":"volcano episodes"},{"type":"opaque","length":76},{"type":"model_text","text":"Looking through your shows.","phase":"commentary"},{"type":"tool_call","id":"call_1","name":"search_episodes","arguments":{"query":"volcano","state":null}},{"type":"tool_result","id":"call_1","output":{"rows":[]}}]"#)
        #expect(response["conversation"].map(JSONWriter.string)
            == #"{"items":[{"type":"tool_call","id":"fc-a","name":"list_shows","arguments":{},"signature_length":8},{"type":"tool_call","id":"fc-b","name":"search_episodes","arguments":{"query":"volcano"}}],"finish_reason":"STOP","usage":{"input":900,"cached":300,"write":0,"output":160,"reasoning":120}}"#)
    }

    @Test("A recorded string that holds a fragment of the key is replaced where it stands, and the rest still records")
    func recordedKeyFragment() throws {
        let fragment = String(ProviderTestKeys.openAIText.dropFirst(8).prefix(10))
        let body = #"{"model":"gpt-6.1-sol","input":[{"role":"developer","content":"Build playlists."},{"type":"function_call_output","call_id":"call_1","output":"{\"rows\":[{\"title\":\"About \#(fragment) today\"},{\"title\":\"Harbor news\"}]}"}],"tools":[]}"#
        let http = AnalysisHTTPRequest(method: "POST", url: URL(string: "https://api.openai.com/v1/responses")!, headers: [], body: Data(body.utf8))

        let record = ConversationExchangeRecord.request(http, provider: .openai, key: ProviderTestKeys.openAI)

        #expect(record["conversation"]?["items"].map(JSONWriter.string)
            == #"[{"type":"tool_result","id":"call_1","output":{"rows":[{"title":{"redacted":true,"reason":"secret_fragment"}},{"title":"Harbor news"}]}}]"#)
        #expect(ProviderTestKeys.openAI.verifiedRecording(record).recorded)
    }

    // MARK: Endings

    struct Unfinished: Sendable {
        var provider: AnalysisProvider
        var status = 200
        var body: String
        var error: ConversationTurnError
    }

    @Test("A turn the model did not finish is a closed failure that keeps what it was billed", arguments: [
        Unfinished(
            provider: .google,
            body: #"{"candidates":[{"content":{"parts":[]},"finishReason":"MALFORMED_FUNCTION_CALL"}],"usageMetadata":{"promptTokenCount":50,"thoughtsTokenCount":20}}"#,
            error: ConversationTurnError(.malformedToolCall, usage: ConversationUsage(input: 50, cached: 0, write: 0, output: 20, reasoning: 20))
        ),
        Unfinished(
            provider: .google,
            body: #"{"candidates":[{"content":{"parts":[{"text":"cut"}]},"finishReason":"MAX_TOKENS"}],"usageMetadata":{"promptTokenCount":50,"candidatesTokenCount":10,"thoughtsTokenCount":20}}"#,
            error: ConversationTurnError(.outputLimit, usage: ConversationUsage(input: 50, cached: 0, write: 0, output: 30, reasoning: 20))
        ),
        Unfinished(
            provider: .openai,
            body: #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[],"usage":{"input_tokens":50,"output_tokens":30,"output_tokens_details":{"reasoning_tokens":30}}}"#,
            error: ConversationTurnError(.outputLimit, usage: ConversationUsage(input: 50, cached: 0, write: 0, output: 30, reasoning: 30))
        ),
        Unfinished(
            provider: .openai,
            body: #"{"output":[],"usage":{"input_tokens":100,"output_tokens":0}}"#,
            error: ConversationTurnError(.malformedAnswer, usage: ConversationUsage(input: 100, cached: 0, write: 0, output: 0, reasoning: 0))
        ),
        Unfinished(
            provider: .google,
            status: 400,
            body: #"{"error":{"code":400,"message":"Function call `list_shows` in the 2. content block is missing a `thought_signature`. See the model's documentation.","status":"INVALID_ARGUMENT"}}"#,
            error: ConversationTurnError(.missingSignature)
        ),
    ])
    func unfinishedTurn(_ exchange: Unfinished) async throws {
        let client = ScriptedHTTPClient(status: exchange.status, body: exchange.body)
        let transport = try Self.transport(exchange.provider, client)
        let modelID = exchange.provider == .google ? "gemini-4-hydrogen" : "gpt-6.1-sol"

        let error = await Self.failure(transport, Self.turn(modelID, [.userText("volcano episodes")], index: 0))

        #expect(error == exchange.error)
    }

    @Test("A number in a reply ends the turn only when writing it back could change it", arguments: zip(
        ["10.0", "0.5", "18446744073709551617"],
        [nil, nil, ConversationFailure.malformedToolCall]
    ))
    func replayedNumber(literal: String, failure: ConversationFailure?) async throws {
        let body = #"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"list_shows","args":{"limit":\#(literal)}}}]},"finishReason":"STOP"}]}"#
        let transport = try Self.transport(.google, ScriptedHTTPClient(status: 200, body: body))

        let error = await Self.failure(transport, Self.turn("gemini-4-hydrogen", [.userText("volcano episodes")], index: 0))

        #expect(error?.failure == failure)
    }
}
