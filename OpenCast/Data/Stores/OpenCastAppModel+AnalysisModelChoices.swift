import OpenCastAnalysis

extension OpenCastAppModel {
    var analysisModelChoiceFeatures: [AnalysisFeature] {
        isPlaylistBuilderEligible
            ? [.adDetection, .chaptersSummary, .playlistBuilder]
            : [.adDetection, .chaptersSummary]
    }
}
