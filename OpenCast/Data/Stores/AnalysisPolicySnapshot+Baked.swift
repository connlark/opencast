import OpenCastAnalysis

nonisolated extension AnalysisPolicySnapshot {
    static var baked: AnalysisPolicySnapshot {
        AnalysisPolicySnapshot(bundle: .baked, source: .baked, fallbackReason: nil, lastRefreshFailure: nil)
    }

    func modelEntry(for feature: AnalysisFeature, provider: AnalysisProvider) -> AnalysisModelEntry? {
        if provider == .custom { return customModel(for: feature) }
        return switch feature {
        case .adDetection:
            adDetection(provider: provider)?.model
        case .chaptersSummary:
            chaptersSummary(provider: provider)?.model
        case .playlistBuilder:
            playlistBuilder?.models.first { $0.provider == provider }
        }
    }
}
