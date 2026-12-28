import OpenCastAnalysis
import OpenCastAnalysisProviders
import Synchronization

nonisolated struct FixedAnalysisKeyTester: AnalysisKeyTesting {
    let results: [AnalysisKeyTestResult]
    let delay: Duration
    let gate: AnalysisKeyTestReleaseGate?
    let tierAnswer: AnalysisTierCheckResult
    private let calls = CallCounter()

    init(result: AnalysisKeyTestResult = .accepted, delay: Duration = .zero) {
        self.init(results: [result], delay: delay)
    }

    init(
        results: [AnalysisKeyTestResult],
        delay: Duration = .zero,
        gate: AnalysisKeyTestReleaseGate? = nil,
        tierAnswer: AnalysisTierCheckResult = .inconclusive
    ) {
        self.results = results.isEmpty ? [.accepted] : results
        self.delay = delay
        self.gate = gate
        self.tierAnswer = tierAnswer
    }

    func test(_ key: AnalysisProviderKey, provider: AnalysisProvider, snapshot: AnalysisPolicySnapshot) async -> AnalysisKeyTestResult {
        await nextResult()
    }

    func testCustom(_ endpoint: CustomAnalysisEndpoint) async -> Result<CustomAnalysisCapabilities, AnalysisProviderFailure> {
        switch await nextResult() {
        case .accepted: .success(endpoint.capabilities)
        case .failed(let failure): .failure(failure)
        }
    }

    func liveTestCustom(
        _ endpoint: CustomAnalysisEndpoint,
        snapshot: AnalysisPolicySnapshot,
        input: AdAnalysisRequest,
        preDispatch: @escaping AnalysisPreDispatchCheck
    ) async throws -> CustomAnalysisLiveTestResult {
        try Task.checkCancellation()
        let adResult = await nextResult()
        try Task.checkCancellation()
        if case .failed(let failure) = adResult { return .adsFailed(failure) }
        let ads: [CustomAnalysisLiveTestResult.Ad] = [
            .init(id: 0, startTime: 28, endTime: 58, confidence: 0.97),
            .init(id: 1, startTime: 212, endTime: 232, confidence: 0.91),
        ]
        let chapterResult = await nextResult()
        try Task.checkCancellation()
        if case .failed(let failure) = chapterResult { return .chaptersFailed(ads: ads, failure: failure) }
        return .success(
            ads: ads,
            chapters: [
                .init(id: 0, startTime: 0, endTime: 58, title: "First light"),
                .init(id: 1, startTime: 58, endTime: 158, title: "Inspecting the image"),
                .init(id: 2, startTime: 158, endTime: 232, title: "Calibrating the camera"),
                .init(id: 3, startTime: 232, endTime: input.transcript.audioDuration, title: "What comes next"),
            ],
            summary: "The team studies the first image from a new telescope and explains how they calibrate its camera."
        )
    }

    private func nextResult() async -> AnalysisKeyTestResult {
        let call = calls.next()
        if let gate {
            await gate.wait(call: call)
        }
        if delay > .zero {
            let delay = delay
            // Detached so cancellation cannot cut the sleep short: a cancelled request still
            // answers, late, as a slow provider would.
            await Task.detached {
                try? await Task.sleep(for: delay)
            }.value
        }
        return results[min(call, results.count) - 1]
    }

    func checkTier(_ key: AnalysisProviderKey, snapshot: AnalysisPolicySnapshot) async -> AnalysisTierCheckResult {
        tierAnswer
    }
}

private nonisolated final class CallCounter: Sendable {
    private let count = Mutex(0)

    func next() -> Int {
        count.withLock { count in
            count += 1
            return count
        }
    }
}
