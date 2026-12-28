import OpenCastAnalysisProviders

nonisolated enum CustomAnalysisLiveTestResult: Sendable, Equatable {
    struct Ad: Identifiable, Sendable, Equatable {
        let id: Int
        let startTime: Double
        let endTime: Double
        let confidence: Double
    }

    struct Chapter: Identifiable, Sendable, Equatable {
        let id: Int
        let startTime: Double
        let endTime: Double
        let title: String
    }

    case adsFailed(AnalysisProviderFailure)
    case chaptersFailed(ads: [Ad], failure: AnalysisProviderFailure)
    case success(ads: [Ad], chapters: [Chapter], summary: String?)
}
