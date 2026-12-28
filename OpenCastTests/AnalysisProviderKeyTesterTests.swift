import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import Synchronization
import Testing
@testable import OpenCast

@MainActor
@Suite("Analysis provider key tester")
struct AnalysisProviderKeyTesterTests {
    private let snapshot = AnalysisPolicySnapshot.baked
    private let googleKey = AnalysisKeyFixtures.key(AnalysisKeyFixtures.googleText)
    private let openAIKey = AnalysisKeyFixtures.key(AnalysisKeyFixtures.openAIText)

    @Test("Live Test returns validated ad and chapter times from the same transcript")
    func liveTestResults() async throws {
        let answer = #"""
        {"spans":[{"kind":"host_read_ad","label":"Bottomless Mug","start_segment_id":4,"end_segment_id":8,
         "confidence":0.92,"evidence_quote":"brought to you by Bottomless Mug",
         "start_quote":"This episode is brought to you by Bottomless Mug","end_quote":"That's code ORBIT."}]}
        """#
        let chapters = #"""
        {"chapters":[{"title":"First light","start_segment_id":0,"end_segment_id":39,"confidence":0.9}],
         "summary":{"summary":"The telescope captures its first image.","one_line_description":"Testing a telescope",
         "claims":[{"text":"The dome is open.","evidence_segment_id":0}]}}
        """#
        let client = ScriptedProviderHTTPClient([completion(answer), completion(chapters)])
        let endpoint = try CustomAnalysisEndpoint(baseURL: "https://example.com/v1", key: openAIKey, modelID: "vendor/model")

        let result = try await AnalysisProviderKeyTester(client: client).liveTestCustom(
            endpoint, snapshot: snapshot, input: try await CustomEndpointSample.orbitReport.request(), preDispatch: { nil }
        )

        #expect(result == .success(
            ads: [.init(id: 0, startTime: 27.78, endTime: 57.94, confidence: 0.92)],
            chapters: [.init(id: 0, startTime: 0, endTime: 299.88, title: "First light")],
            summary: "The telescope captures its first image."
        ))
        #expect(client.sentCount == 2)
    }

    @Test("Live Test stops at a rejected ad request to the negotiated endpoint")
    func liveTestRejection() async throws {
        let client = StubAnalysisHTTPClient(.success(response(401, "{}")))
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: "https://example.com/v1", key: openAIKey, modelID: "vendor/model",
            capabilities: .init(schema: false, reasoningEffort: false, maxCompletionTokens: true)
        )

        let result = try await AnalysisProviderKeyTester(client: client).liveTestCustom(
            endpoint, snapshot: snapshot, input: try await CustomEndpointSample.deepDiveAI.request(), preDispatch: { nil }
        )

        #expect(result == .adsFailed(.invalidKey))
        #expect(client.requests.count == 1)
        let request = try #require(client.requests.first)
        #expect(request.url.absoluteString == "https://example.com/v1/chat/completions")
        let body = try JSONParser.parse(String(decoding: try #require(request.body), as: UTF8.self))
        #expect(body["model"] == .string("vendor/model"))
        #expect(body["response_format"] == nil)
        #expect(body["reasoning_effort"] == nil)
        #expect(body["max_completion_tokens"] != nil)
    }

    @Test("Live Test keeps the ad result when the provider declines Chapters & Summary")
    func liveTestPartialResult() async throws {
        let client = ScriptedProviderHTTPClient([completion(AnalysisRunTestFixtures.answer(window: 1)), response(402, "{}")])
        let endpoint = try CustomAnalysisEndpoint(baseURL: "https://example.com/v1", key: openAIKey, modelID: "vendor/model")

        let result = try await AnalysisProviderKeyTester(client: client).liveTestCustom(
            endpoint, snapshot: snapshot, input: AnalysisRunTestFixtures.request(), preDispatch: { nil }
        )

        #expect(result == .chaptersFailed(
            ads: [.init(id: 0, startTime: 180, endTime: 210, confidence: 0.92)], failure: .billingOrQuota
        ))
        #expect(client.sentCount == 2)
    }

    @Test("Cancelling a Live Test with an outstanding ad request stops the next charge")
    func liveTestCancellation() async throws {
        let gate = AsyncTestGate()
        let client = StubAnalysisHTTPClient(.success(completion(#"{"spans":[]}"#)), gate: gate)
        let endpoint = try CustomAnalysisEndpoint(baseURL: "https://example.com/v1", key: openAIKey, modelID: "vendor/model")
        let task = Task {
            try await AnalysisProviderKeyTester(client: client).liveTestCustom(
                endpoint, snapshot: snapshot, input: AnalysisRunTestFixtures.request(), preDispatch: { nil }
            )
        }
        #expect(await waitUntil { !client.requests.isEmpty })
        task.cancel()
        await gate.release()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(client.requests.count == 1)
    }

    @Test("Removing a saved endpoint mid-preview prevents billing the next analysis")
    func liveTestCredentialRemoval() async throws {
        let gate = AsyncTestGate()
        let client = StubAnalysisHTTPClient(.success(completion(#"{"spans":[]}"#)), gate: gate)
        let keys = AnalysisProviderKeyStore(storage: InMemoryAnalysisProviderKeyStorage())
        let endpoint = try CustomAnalysisEndpoint(baseURL: "https://example.com/v1", key: openAIKey, modelID: "vendor/model")
        try keys.save(endpoint, syncs: false)
        let app = OpenCastAppModel(
            library: LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory()),
            analysisPolicy: .fixed(.baked),
            analysisKeys: keys,
            analysisKeyTester: AnalysisProviderKeyTester(client: client),
            allowsAutomaticFeedRefresh: false
        )
        let editor = CustomEndpointEditor()
        editor.load(from: keys)
        editor.runLiveTest(using: app)
        #expect(await waitUntil { !client.requests.isEmpty })
        try keys.remove(provider: .custom, includingSyncedCopy: false)
        await gate.release()
        try #require(await waitUntil { !editor.isRunningLiveTest })
        #expect(client.requests.count == 1)
        #expect(editor.liveResult == nil)
    }

    private func completion(_ text: String) -> AnalysisHTTPResponse {
        response(200, #"{"choices":[{"message":{"content":\#(JSONWriter.string(.string(text)))},"finish_reason":"stop"}]}"#)
    }

    @Test("The tier check is one request to the paid-only model with the key, and says what Google answered")
    func tierCheck() async throws {
        let client = StubAnalysisHTTPClient(.success(response(200, "{}")))

        let answer = await AnalysisProviderKeyTester(client: client).checkTier(googleKey, snapshot: snapshot)

        #expect(answer == .notFreeTier)
        let request = try #require(client.requests.first)
        #expect(client.requests.count == 1)
        #expect(request.url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-pro-latest:generateContent")
        #expect(request.header("x-goog-api-key") == AnalysisKeyFixtures.googleText)
    }

    @Test("A failed tier check is inconclusive, and Test's answer stands apart from it")
    func tierCheckFailure() async {
        let client = StubAnalysisHTTPClient(.success(response(503, "{}")))

        #expect(await AnalysisProviderKeyTester(client: client).checkTier(googleKey, snapshot: snapshot) == .inconclusive)
    }

    @Test("A 2xx from Gemini's countTokens on the ad entry's model is accepted, with only the key header")
    func geminiAccepted() async throws {
        let client = StubAnalysisHTTPClient(.success(response(200, #"{"totalTokens":1}"#)))

        let result = await AnalysisProviderKeyTester(client: client).test(googleKey, provider: .google, snapshot: snapshot)

        #expect(result == .accepted)
        let request = try #require(client.requests.first)
        let modelID = try #require(snapshot.adDetection(provider: .google)?.model.modelID)
        #expect(client.requests.count == 1)
        #expect(request.method == "POST")
        #expect(request.url.host() == AnalysisProvider.google.pinnedHost)
        #expect(request.url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/\(modelID):countTokens")
        #expect(request.header("x-goog-api-key") == AnalysisKeyFixtures.googleText)
        #expect(request.header("authorization") == nil)
        #expect(!String(decoding: request.body ?? Data(), as: UTF8.self).contains(AnalysisKeyFixtures.googleText))
    }

    @Test("Gemini's API_KEY_INVALID is an invalid key")
    func geminiInvalidKey() async {
        let body = #"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID","domain":"googleapis.com"}]}}"#
        let client = StubAnalysisHTTPClient(.success(response(400, body)))

        let result = await AnalysisProviderKeyTester(client: client).test(googleKey, provider: .google, snapshot: snapshot)

        #expect(result == .failed(.invalidKey))
    }

    @Test("Gemini's 429 naming billing is billing or quota")
    func geminiBilling() async {
        let body = #"{"error":{"code":429,"message":"Your project has exceeded its billing quota.","status":"RESOURCE_EXHAUSTED"}}"#
        let client = StubAnalysisHTTPClient(.success(response(429, body)))

        let result = await AnalysisProviderKeyTester(client: client).test(googleKey, provider: .google, snapshot: snapshot)

        #expect(result == .failed(.billingOrQuota))
    }

    @Test("A 2xx from OpenAI's GET /models is accepted, with only the bearer header")
    func openAIAccepted() async throws {
        let client = StubAnalysisHTTPClient(.success(response(200, #"{"object":"list","data":[]}"#)))

        let result = await AnalysisProviderKeyTester(client: client).test(openAIKey, provider: .openai, snapshot: snapshot)

        #expect(result == .accepted)
        let request = try #require(client.requests.first)
        #expect(client.requests.count == 1)
        #expect(request.method == "GET")
        #expect(request.url.absoluteString == "https://api.openai.com/v1/models")
        #expect(request.header("authorization") == "Bearer \(AnalysisKeyFixtures.openAIText)")
        #expect(request.header("x-goog-api-key") == nil)
        #expect(request.body == nil)
    }

    @Test("OpenAI's 401 is an invalid key")
    func openAIInvalidKey() async {
        let body = #"{"error":{"message":"Incorrect API key provided.","type":"invalid_request_error","code":"invalid_api_key"}}"#
        let client = StubAnalysisHTTPClient(.success(response(401, body)))

        let result = await AnalysisProviderKeyTester(client: client).test(openAIKey, provider: .openai, snapshot: snapshot)

        #expect(result == .failed(.invalidKey))
    }

    @Test("OpenAI's 429 insufficient_quota is billing or quota")
    func openAIInsufficientQuota() async {
        let body = #"{"error":{"message":"You exceeded your current quota.","type":"insufficient_quota","code":"insufficient_quota"}}"#
        let client = StubAnalysisHTTPClient(.success(response(429, body)))

        let result = await AnalysisProviderKeyTester(client: client).test(openAIKey, provider: .openai, snapshot: snapshot)

        #expect(result == .failed(.billingOrQuota))
    }

    @Test("A transport failure is unreachable for either provider")
    func transportFailureIsUnreachable() async {
        let client = StubAnalysisHTTPClient(.failure(.network))
        let tester = AnalysisProviderKeyTester(client: client)

        #expect(await tester.test(googleKey, provider: .google, snapshot: snapshot) == .failed(.unreachable))
        #expect(await tester.test(openAIKey, provider: .openai, snapshot: snapshot) == .failed(.unreachable))
    }

    @Test("No endpoint or no model for the provider is model unavailable, and nothing is sent")
    func missingEndpointOrModel() async {
        var withoutEndpoint = AnalysisPolicyBundle.baked
        withoutEndpoint.providers[.openai] = nil
        var withoutModels = AnalysisPolicyBundle.baked
        withoutModels.features.adDetection.qualifiedModels.removeAll { $0.provider == .openai }
        withoutModels.features.chaptersSummary.allowedModels.removeAll { $0.provider == .openai }
        let client = StubAnalysisHTTPClient(.success(response(200, "{}")))
        let tester = AnalysisProviderKeyTester(client: client)

        #expect(await tester.test(openAIKey, provider: .openai, snapshot: Self.snapshot(withoutEndpoint)) == .failed(.modelUnavailable))
        #expect(await tester.test(openAIKey, provider: .openai, snapshot: Self.snapshot(withoutModels)) == .failed(.modelUnavailable))
        #expect(client.requests.isEmpty)
    }

    @Test("An OpenAI key without an ad-detection entry is tested against the Chapters & Summary entry")
    func openAIFallsBackToChaptersEntry() async {
        var bundle = AnalysisPolicyBundle.baked
        bundle.features.adDetection.qualifiedModels.removeAll { $0.provider == .openai }
        let client = StubAnalysisHTTPClient(.success(response(200, "{}")))

        let result = await AnalysisProviderKeyTester(client: client).test(openAIKey, provider: .openai, snapshot: Self.snapshot(bundle))

        #expect(result == .accepted)
        #expect(client.requests.count == 1)
    }

    @Test("An endpoint the transport refuses is a rejected request, and nothing is sent")
    func refusedEndpointIsRejected() async throws {
        var bundle = AnalysisPolicyBundle.baked
        bundle.providers[.google]?.baseURL = try #require(URL(string: "https://example.com/v1beta"))
        let client = StubAnalysisHTTPClient(.success(response(200, "{}")))

        let result = await AnalysisProviderKeyTester(client: client).test(googleKey, provider: .google, snapshot: Self.snapshot(bundle))

        #expect(result == .failed(.requestRejected))
        #expect(client.requests.isEmpty)
    }

    @Test("A fixed tester answers its seeded results in call order, the last repeating")
    func fixedTesterAnswersInCallOrder() async {
        let tester = FixedAnalysisKeyTester(results: [.failed(.invalidKey), .accepted])

        #expect(await tester.test(googleKey, provider: .google, snapshot: snapshot) == .failed(.invalidKey))
        #expect(await tester.test(googleKey, provider: .google, snapshot: snapshot) == .accepted)
        #expect(await tester.test(googleKey, provider: .google, snapshot: snapshot) == .accepted)
    }

    @Test("A cancelled fixed test still waits out its delay and answers late")
    func fixedTesterDelaySurvivesCancellation() async {
        let tester = FixedAnalysisKeyTester(result: .failed(.timeout), delay: .milliseconds(300))
        let clock = ContinuousClock()
        let started = clock.now
        let googleKey = googleKey
        let snapshot = snapshot
        let request = Task {
            await tester.test(googleKey, provider: .google, snapshot: snapshot)
        }
        request.cancel()

        #expect(await request.value == .failed(.timeout))
        #expect(clock.now - started >= .milliseconds(250))
    }

    @Test("The UI test's Darwin notification releases a gated test")
    func gateReleasesOnItsDarwinNotification() async throws {
        let gate = AnalysisKeyTestReleaseGate(calls: 1)
        let answered = Mutex(false)
        let waiting = Task {
            await gate.wait(call: 1)
            answered.withLock { $0 = true }
        }

        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(AnalysisKeyTestReleaseGate.releaseName(call: 1) as CFString),
            nil,
            nil,
            true
        )

        #expect(await waitUntil { answered.withLock { $0 } })
        gate.release(call: 1)
        await waiting.value
    }

    private func response(_ status: Int, _ body: String) -> AnalysisHTTPResponse {
        AnalysisHTTPResponse(status: status, contentType: "application/json", body: Data(body.utf8))
    }

    private static func snapshot(_ bundle: AnalysisPolicyBundle) -> AnalysisPolicySnapshot {
        AnalysisPolicySnapshot(bundle: bundle, source: .baked, fallbackReason: nil, lastRefreshFailure: nil)
    }
}

private final class StubAnalysisHTTPClient: AnalysisHTTPClient {
    private let outcome: Result<AnalysisHTTPResponse, AnalysisHTTPFailure>
    private let gate: AsyncTestGate?
    private let sent = Mutex<[AnalysisHTTPRequest]>([])

    init(_ outcome: Result<AnalysisHTTPResponse, AnalysisHTTPFailure>, gate: AsyncTestGate? = nil) {
        self.outcome = outcome
        self.gate = gate
    }

    var requests: [AnalysisHTTPRequest] {
        sent.withLock { $0 }
    }

    func send(
        _ request: AnalysisHTTPRequest,
        timeoutSeconds: Double,
        maximumBodyBytes: Int
    ) async throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse {
        sent.withLock { $0.append(request) }
        await gate?.wait()
        return try outcome.get()
    }
}
