import OpenCastAnalysis
import OpenCastAnalysisProviders

/// The transport registers the key with the redacting logger itself.
nonisolated struct AnalysisProviderKeyTester: AnalysisKeyTesting {
    private let client: any AnalysisHTTPClient
    private let logger: RedactingLogger

    init(
        client: any AnalysisHTTPClient = URLSessionAnalysisHTTPClient(),
        logger: RedactingLogger = RedactingLogger(category: "AnalysisKeyTest")
    ) {
        self.client = client
        self.logger = logger
    }

    func test(_ key: AnalysisProviderKey, provider: AnalysisProvider, snapshot: AnalysisPolicySnapshot) async -> AnalysisKeyTestResult {
        guard let endpoint = snapshot.bundle.providers[provider],
              let model = snapshot.adDetection(provider: provider)?.model
                ?? snapshot.chaptersSummary(provider: provider)?.model
        else {
            return .failed(.modelUnavailable)
        }
        let transport: any AnalysisKeyedTransport
        do {
            transport = try makeTransport(provider: provider, endpoint: endpoint, key: key)
        } catch {
            return .failed(.requestRejected)
        }
        return await transport.testKey(model: model)
    }

    func testCustom(_ endpoint: CustomAnalysisEndpoint) async -> Result<CustomAnalysisCapabilities, AnalysisProviderFailure> {
        await CustomAnalysisTransport(endpoint: endpoint, client: client, logger: logger).probe()
    }

    @concurrent
    func liveTestCustom(
        _ endpoint: CustomAnalysisEndpoint,
        snapshot: AnalysisPolicySnapshot,
        input: AdAnalysisRequest,
        preDispatch: @escaping AnalysisPreDispatchCheck
    ) async throws -> CustomAnalysisLiveTestResult {
        try Task.checkCancellation()
        guard let adPolicy = endpoint.adDetection(in: snapshot),
              let chaptersPolicy = endpoint.chaptersSummary(in: snapshot)
        else { return .adsFailed(.modelUnavailable) }

        func runner(_ sends: AnalysisProviderSendLog) -> AnalysisRunner {
            AnalysisRunner(transport: CustomAnalysisTransport(
                endpoint: endpoint, client: client, observer: sends, logger: logger, preDispatch: preDispatch
            ))
        }

        let adSends = AnalysisProviderSendLog()
        let adOutcome = await runner(adSends).detectAds(input, policy: adPolicy)
        try Task.checkCancellation()
        guard case .adDetection(let response) = adOutcome else {
            return .adsFailed(AnalysisProviderFailure.resolve(adOutcome, sends: adSends.sends) ?? .requestRejected)
        }
        let ads = response.spans.enumerated().map { index, span in
            CustomAnalysisLiveTestResult.Ad(
                id: index, startTime: span.startTime, endTime: span.endTime, confidence: span.confidence
            )
        }

        let chapterSends = AnalysisProviderSendLog()
        let chapterOutcome = await runner(chapterSends).generateChapters(input.chaptersRequest, policy: chaptersPolicy)
        try Task.checkCancellation()
        guard case .chaptersSummary(let analysis) = chapterOutcome else {
            let failure = AnalysisProviderFailure.resolve(chapterOutcome, sends: chapterSends.sends) ?? .requestRejected
            return .chaptersFailed(ads: ads, failure: failure)
        }
        let chapters = analysis.chapters.enumerated().map { index, chapter in
            CustomAnalysisLiveTestResult.Chapter(
                id: index, startTime: chapter.startTime, endTime: chapter.endTime, title: chapter.title
            )
        }
        return .success(ads: ads, chapters: chapters, summary: analysis.summary?.summary)
    }

    func checkTier(_ key: AnalysisProviderKey, snapshot: AnalysisPolicySnapshot) async -> AnalysisTierCheckResult {
        guard let endpoint = snapshot.bundle.providers[.google],
              let transport = try? GeminiAnalysisTransport(endpoint: endpoint, key: key, client: client, pacer: nil, logger: logger)
        else {
            return .inconclusive
        }
        return await transport.checkTier()
    }

    private func makeTransport(
        provider: AnalysisProvider,
        endpoint: AnalysisProviderEndpoint,
        key: AnalysisProviderKey
    ) throws(AnalysisProviderConfigurationError) -> any AnalysisKeyedTransport {
        switch provider {
        case .google:
            return try GeminiAnalysisTransport(endpoint: endpoint, key: key, client: client, pacer: nil, logger: logger)
        case .openai:
            return try OpenAIAnalysisTransport(endpoint: endpoint, key: key, client: client, pacer: nil, logger: logger)
        case .custom:
            throw .unpinnedEndpoint
        }
    }
}

private extension AdAnalysisRequest {
    nonisolated var chaptersRequest: TranscriptAnalysisRequest {
        TranscriptAnalysisRequest(
            requestID: requestID,
            episodeID: episodeID,
            podcastID: podcastID,
            episodeTitle: episodeTitle,
            podcastTitle: podcastTitle,
            transcript: TranscriptAnalysisTranscript(
                languageCode: transcript.languageCode,
                audioDuration: transcript.audioDuration,
                modelIdentifier: transcript.modelIdentifier,
                modelVersion: transcript.modelVersion,
                modelTreeSHA256: transcript.modelTreeSHA256,
                fingerprint: transcript.fingerprint,
                updatedAt: transcript.updatedAt,
                state: transcript.state,
                segmentCount: transcript.segmentCount
            ),
            segments: segments
        )
    }
}
