import Foundation

struct AccurateModelNoticeRule: NoticeRule {
    static let notice = Notice(
        id: "accurate-model-tip",
        symbol: "waveform",
        title: "Sharper transcripts",
        summary: "Try the Accurate transcript model",
        body: "Accurate gets names and numbers right, for shows in English. You have Fast selected now. The model is about 465 MB.",
        primaryTitle: "Switch to Accurate",
        route: .transcription
    )

    private static let minimumTranscripts = 3
    private static let recentPeriod: TimeInterval = 14 * 24 * 60 * 60
    private static let minimumFreeSpace: Int64 = 1_000_000_000

    let id = Self.notice.id

    func notice(from signals: NoticeSignals) async -> Notice? {
        guard signals.transcriptionChoice == .fastTinyEnglish,
              !signals.prefersAppleSpeech,
              !signals.isAccurateInstalled,
              !signals.isAccurateOperationRunning,
              signals.transcripts.count(where: { isRecentFastTranscript($0, now: signals.now) }) >= Self.minimumTranscripts,
              let freeSpace = await signals.freeSpace(),
              freeSpace >= Self.minimumFreeSpace
        else {
            return nil
        }
        return Self.notice
    }

    /// Fast covers Apple Speech too: with Fast selected, an ad-detection pass can transcribe with it.
    private func isRecentFastTranscript(_ record: EpisodeTranscriptRecord, now: Date) -> Bool {
        let age = now.timeIntervalSinceReferenceDate - record.updatedAt.timeIntervalSinceReferenceDate
        return record.state == .completed
            && [.localWhisper, .appleSpeech].contains(record.engineProvenance)
            && EpisodeTranscriptionPlanResolver.accurateTranscribes(podcastLanguageCode: record.languageCode)
            && age <= Self.recentPeriod
    }
}
