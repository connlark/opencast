import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import Testing

@Suite("Custom analysis endpoints")
struct CustomAnalysisTransportTests {
    let snapshot = AnalysisPolicySnapshot(bundle: .baked, source: .baked, fallbackReason: nil, lastRefreshFailure: nil)

    @Test("Plain HTTP requires an unambiguous home address", arguments: [
        ("10.2.3.4:8080", true), ("172.16.0.1", true), ("172.31.255.254", true),
        ("192.168.2.5", true), ("100.64.0.1", true), ("100.127.255.255", true),
        ("[fc00::1]", true), ("[fdff::1]:8000", true), ("studio.local", true),
        ("172.15.0.1", false), ("172.32.0.1", false), ("100.63.0.1", false), ("100.128.0.1", false),
        ("127.0.0.1", false), ("[fe80::1]", false), ("[::ffff:10.1.2.3]", false),
        ("010.0.0.1", false), ("10.1", false), ("10.1.2.3.example.com", false),
        ("local", false), ("studio.local.example.com", false),
    ])
    func homeAddress(_ host: String, _ accepted: Bool) {
        #expect((CustomAnalysisEndpoint.validatedBaseURL("http://\(host)/v1") != nil) == accepted)
    }

    @Test("Base addresses reject credentials, invalid ports and ambiguous paths", arguments: [
        "https://user:secret@example.com", "https://example.com:0", "https://example.com:65536",
        "https://example.com?key=test", "https://example.com/v1#fragment", "https://example.com//api",
        "https://example.com/../api", "https://example.com/%2E%2E/api", "https://example.com\\@studio.local",
        "https://API.openai.com:443/v1", "https://generativelanguage.googleapis.com./v1",
    ])
    func unsafeBaseURL(_ text: String) {
        #expect(CustomAnalysisEndpoint.validatedBaseURL(text) == nil)
    }

    @Test("Custom headers cannot replace credentials or interfere with request framing", arguments: [
        [AnalysisHTTPHeader("AuThoRizaTion", "other")], [.init("Host", "other")],
        [.init("Content-Length", "1")], [.init("Proxy-Authorization", "other")],
        [.init("x-token", "first"), .init("X-Token", "second")],
        [.init("x-token", "safe\r\nCookie: abc")], [.init("invalid name", "abc")],
    ])
    func reservedHeaders(_ headers: [AnalysisHTTPHeader]) {
        #expect(throws: CustomAnalysisEndpointError.self) {
            try CustomAnalysisEndpoint(baseURL: "https://example.com", key: ProviderTestKeys.openAI, modelID: "model", headers: headers)
        }
    }

    @Test("An OpenRouter key refusal stops before the paid probe")
    func badKey() async throws {
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: "https://OpenRouter.ai/api/v1/", key: ProviderTestKeys.openAI, modelID: "vendor/model"
        )
        let client = ScriptedHTTPClient(status: 401, body: "{}")
        let result = await CustomAnalysisTransport(endpoint: endpoint, client: client).probe()
        #expect(result == .failure(.invalidKey))
        #expect(client.requests.map(\.method) == ["GET"])
        #expect(client.requests.first?.url.absoluteString == "https://openrouter.ai/api/v1/key")
    }

    @Test("Ad repair reuses the same session header and stays on the selected OpenRouter route")
    func repair() async throws {
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: CustomAnalysisEndpoint.openRouterBaseURL, key: ProviderTestKeys.openAI,
            modelID: "vendor/chat@2026:free", headers: [.init("X-Session", "session-{run_id}")], denyDataCollection: true
        )
        let policy = try #require(endpoint.adDetection(in: snapshot))
        let client = ScriptedHTTPClient([
            Self.completion("{}"),
            Self.completion(AnalysisRunnerTests.validAds.replacing("Sister show promo", with: "Router session promo")),
        ])
        let sends = AnalysisProviderSendLog()
        let clock = AnalysisFrozenClock()
        let transport = CustomAnalysisTransport(endpoint: endpoint, runID: "first", client: client, observer: sends, clock: clock)
        let runner = AnalysisRunner(transport: transport, clock: clock)
        let outcome = await runner.detectAds(AnalysisRunnerTests.carousel, policy: policy)
        guard case .adDetection(let response) = outcome else {
            Issue.record("The corrected answer was rejected")
            return
        }
        #expect(response.model == "custom")
        #expect(response.spans.count == 1)
        #expect(sends.sends.map(\.modelID) == ["custom", "custom"])
        #expect(sends.sends.first?.usage == AnalysisBilledUsage(input: 18, cached: 5, write: 1, output: 10, reasoning: 4, costUSD: 0.00023))
        #expect(client.timeouts == [300, 300])
        #expect(client.requests.map { $0.header("X-Session") } == ["session-first", "session-first"])
        let repair = try #require(client.requests.last)
        #expect(repair.url.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(repair.header("authorization") == "Bearer \(ProviderTestKeys.openAIText)")
        let body = try Self.body(repair)
        #expect(body["model"] == .string("vendor/chat@2026:free"))
        #expect(body["max_tokens"] == .integer(16_384))
        #expect(body["reasoning_effort"] == .string("medium"))
        #expect(body["provider"] == .object(["require_parameters": .bool(true), "data_collection": .string("deny")]))
        #expect(body["messages"]?.arrayValue?.compactMap { $0["role"]?.stringValue } == ["system", "user", "assistant", "user"])
        let format = try #require(body["response_format"]?["json_schema"])
        #expect(format["name"] == .string("podcast_ad_breaks"))
        #expect(format["strict"] == .bool(true))
        #expect(format["schema"]?["properties"]?["spans"]?["items"]?["additionalProperties"] == .bool(false))
    }

    @Test("Chapters uses the accepted Test options after reloading the complete credential")
    func negotiatedChapters() async throws {
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: "https://example.com:8000/api/v1/", key: ProviderTestKeys.openAI,
            modelID: "local-v1", thinking: "low", headers: [.init("X-Gateway", "privateValue")]
        )
        let client = ScriptedHTTPClient([
            Self.unsupported("max_tokens"), Self.unsupported("reasoning_effort"), Self.unsupported("response_format"),
            Self.completion(#"{"ok":true}"#), Self.completion(AnalysisRunnerTests.validChapters),
        ])
        let capabilities = try await CustomAnalysisTransport(endpoint: endpoint, client: client).probe().get()
        let credential = endpoint.with(capabilities: capabilities).credential
        #expect(credential.digest != endpoint.credential.digest)
        let stored = try #require(credential.withData { AnalysisProviderKey(String(decoding: $0, as: UTF8.self)) })
        #expect(stored.verifier.verifyAppText("privateValue") == .secretFragment)
        #expect(stored.verifier.verifyAppText(ProviderTestKeys.openAIText) == .secretFragment)
        let restored = try #require(stored.customEndpoint)
        let policy = try #require(restored.chaptersSummary(in: snapshot))
        let clock = AnalysisFrozenClock()
        let sends = AnalysisProviderSendLog()
        let transport = CustomAnalysisTransport(endpoint: restored, client: client, observer: sends, clock: clock)
        let runner = AnalysisRunner(transport: transport, clock: clock)
        let outcome = await runner.generateChapters(AnalysisRunnerTests.chapters, policy: policy)
        guard case .chaptersSummary = outcome else {
            Issue.record("The chapters were rejected")
            return
        }
        let request = try #require(client.requests.last)
        #expect(request.url.absoluteString == "https://example.com:8000/api/v1/chat/completions")
        #expect(request.header("x-gateway") == "privateValue")
        #expect(client.timeouts.last == 300)
        let body = try Self.body(request)
        #expect(body["max_completion_tokens"] == .integer(32_768))
        #expect(body["max_tokens"] == nil && body["response_format"] == nil && body["reasoning_effort"] == nil)
        #expect(body["provider"] == nil && sends.sends.last?.usage?.costUSD == nil)
        #expect(body["messages"]?.arrayValue?.first?["content"]?.stringValue?.contains("start_segment_id") == true)
    }

    @Test("A rejected probe never drops routing safeguards on OpenRouter")
    func strictProbe() async throws {
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: CustomAnalysisEndpoint.openRouterBaseURL, key: ProviderTestKeys.openAI, modelID: "vendor/model"
        )
        let client = ScriptedHTTPClient([
            ConversationTransportTests.answered(#"{"data":{}}"#),
            Self.unsupported("response_format"),
            Self.completion(#"{"ok":true}"#),
        ])
        let result = await CustomAnalysisTransport(endpoint: endpoint, client: client).probe()
        #expect(result == .failure(.requestRejected))
        #expect(client.requests.map(\.method) == ["GET", "POST"])
    }

    @Test("Custom errors distinguish a temporary budget hold from final billing and model failures", arguments: [
        (401, nil as String?, AnalysisProviderFailure.invalidKey, AnalysisTransportError.rejected(status: 401)),
        (402, nil, .billingOrQuota, .quotaExhausted),
        (402, "9", .rateLimited, .retryable(status: 402, retryAfterSeconds: 9)),
        (403, nil, .requestRejected, .rejected(status: 403)),
        (404, nil, .modelUnavailable, .rejected(status: 404)),
        (408, nil, .timeout, .timeout),
        (429, "4", .rateLimited, .retryable(status: 429, retryAfterSeconds: 4)),
        (502, nil, .overloaded, .retryable(status: 502, retryAfterSeconds: nil)),
        (503, "4", .noMatchingProvider, .rejected(status: 503)),
    ])
    func failure(_ status: Int, _ retry: String?, _ listener: AnalysisProviderFailure, _ error: AnalysisTransportError) async throws {
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: CustomAnalysisEndpoint.openRouterBaseURL, key: ProviderTestKeys.openAI, modelID: "vendor/model"
        )
        let client = ScriptedHTTPClient(status: status, body: "{}", retryAfter: retry)
        let sends = AnalysisProviderSendLog()
        let transport = CustomAnalysisTransport(endpoint: endpoint, client: client, observer: sends)
        let policy = try #require(endpoint.adDetection(in: snapshot))
        let result = await ProviderTestSupport.sendResult(transport, try ProviderTestSupport.adWindowRequest(model: policy.model))
        #expect(result == .failure(error))
        #expect(sends.sends.first?.failure == listener)
    }

    @Test("A billed error inside HTTP 200 ends the run without a paid repair")
    func embeddedFailure() async throws {
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: CustomAnalysisEndpoint.openRouterBaseURL, key: ProviderTestKeys.openAI, modelID: "vendor/model"
        )
        let client = ScriptedHTTPClient(
            status: 200, body: #"{"error":{"code":402},"usage":{"cost":0.00004}}"#
        )
        let sends = AnalysisProviderSendLog()
        let transport = CustomAnalysisTransport(endpoint: endpoint, client: client, observer: sends)
        let runner = AnalysisRunner(transport: transport, clock: AnalysisFrozenClock())
        let outcome = await runner.detectAds(AnalysisRunnerTests.carousel, policy: try #require(endpoint.adDetection(in: snapshot)))
        #expect(AnalysisProviderFailure.resolve(outcome, sends: sends.sends) == .billingOrQuota)
        #expect(sends.sends.map(\.usage?.costUSD) == [0.00004])
    }

    @Test("A denied local connection stops an episode run and identifies the permission")
    func localNetworkDenied() async throws {
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: "https://studio.local/v1", key: ProviderTestKeys.openAI, modelID: "model"
        )
        let client = ScriptedHTTPClient([.fail(.localNetworkDenied), Self.completion(AnalysisRunnerTests.validAds)])
        let sends = AnalysisProviderSendLog()
        let transport = CustomAnalysisTransport(endpoint: endpoint, client: client, observer: sends)
        let runner = AnalysisRunner(transport: transport, clock: AnalysisFrozenClock())
        let outcome = await runner.detectAds(AnalysisRunnerTests.carousel, policy: try #require(endpoint.adDetection(in: snapshot)))
        #expect(AnalysisProviderFailure.resolve(outcome, sends: sends.sends) == .localNetworkDenied)
        #expect(client.requests.count == 1)
    }

    @Test("An incomplete or secret-bearing chat reply cannot reach the reply cache", arguments: [
        ("length", "", "MAX_TOKENS"), ("stop", "", "MALFORMED_RESPONSE"),
        ("stop", #"{"label":"secret\u0056alue"}"#, "MALFORMED_RESPONSE"),
        ("stop", #"{"label":"x"}"#, "MALFORMED_RESPONSE"),
    ])
    func unsafeAnswer(_ finish: String, _ text: String, _ expected: String) async throws {
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: "http://studio.local:8080/v1", key: ProviderTestKeys.openAI,
            modelID: "model", headers: [.init("X-Gateway", "secretValue"), .init("X-Extra", "x")]
        )
        let client = ScriptedHTTPClient([Self.completion(text, finish: finish)])
        let transport = CustomAnalysisTransport(endpoint: endpoint, client: client)
        let policy = try #require(endpoint.adDetection(in: snapshot))
        let result = try await transport.send(ProviderTestSupport.adWindowRequest(model: policy.model))
        guard case .answer(let answer) = result else {
            Issue.record("Expected a normalized answer")
            return
        }
        #expect(answer.texts.isEmpty)
        #expect(answer.finishReason == expected)
    }

    static func body(_ request: AnalysisHTTPRequest) throws -> JSONValue {
        try JSONParser.parse(String(decoding: try #require(request.body), as: UTF8.self))
    }

    static func unsupported(_ name: String) -> ScriptedHTTPClient.Step {
        let body = #"{"error":{"code":"unsupported_parameter","param":"\#(name)"}}"#
        return .respond(AnalysisHTTPResponse(status: 400, body: Data(body.utf8)))
    }

    static func completion(_ text: String, finish: String = "stop") -> ScriptedHTTPClient.Step {
        let content = JSONWriter.string(.string(text))
        return ConversationTransportTests.answered("""
        {"choices":[{"message":{"role":"assistant","content":\(content)},"finish_reason":"\(finish)"}],
         "usage":{"prompt_tokens":18,"prompt_tokens_details":{"cached_tokens":5,"cache_write_tokens":1},
                  "completion_tokens":10,"completion_tokens_details":{"reasoning_tokens":4},"cost":0.00023}}
        """)
    }
}
