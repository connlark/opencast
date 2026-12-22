import Foundation
import Testing
@testable import OpenCast

@MainActor
@Suite("Accurate model notice rule")
struct AccurateModelNoticeRuleTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var thirdEngine = "local_whisper"
        var thirdLanguage = "en-US"
        var thirdUpdatedAt = 799_000_000.0
        var hasThirdTranscript = true
        var isAccurateInstalled = false
        var prefersAppleSpeech = false
        var freeSpace: Int64? = 1_000_000_000
        var isDue = false
    }

    @Test("The tip is due only for a listener on Fast with three recent English transcripts and room for Accurate", arguments: [
        Row(testDescription: "typical", isDue: true),
        Row(testDescription: "two transcripts", hasThirdTranscript: false),
        Row(testDescription: "a 15-day-old transcript", thirdUpdatedAt: 798_704_000),
        Row(testDescription: "a Parakeet transcript", thirdEngine: "local_parakeet"),
        Row(testDescription: "a remote transcript", thirdEngine: "remote_whisper"),
        Row(testDescription: "a German show", thirdLanguage: "de"),
        Row(testDescription: "Accurate installed", isAccurateInstalled: true),
        Row(testDescription: "Apple Speech preferred", prefersAppleSpeech: true),
        Row(testDescription: "under 1 GB free", freeSpace: 999_999_999),
        Row(testDescription: "unreadable volume", freeSpace: nil),
    ])
    func dueOnlyWhenEveryConditionHolds(row: Row) async {
        var transcripts = [
            transcript(engine: "local_whisper", language: "en", updatedAt: 799_990_000),
            transcript(engine: "apple_speech", language: "en-US", updatedAt: 799_900_000),
        ]
        if row.hasThirdTranscript {
            transcripts.append(transcript(engine: row.thirdEngine, language: row.thirdLanguage, updatedAt: row.thirdUpdatedAt))
        }
        let signals = NoticeSignals(
            now: Date(timeIntervalSinceReferenceDate: 800_000_000),
            transcriptionChoice: .fastTinyEnglish,
            prefersAppleSpeech: row.prefersAppleSpeech,
            isAccurateInstalled: row.isAccurateInstalled,
            isAccurateOperationRunning: false,
            transcripts: transcripts,
            freeSpace: { row.freeSpace }
        )

        let notice = await AccurateModelNoticeRule().notice(from: signals)

        #expect((notice != nil) == row.isDue)
    }

    private func transcript(engine: String, language: String, updatedAt: TimeInterval) -> EpisodeTranscriptRecord {
        let record = EpisodeTranscriptRecord(
            episodeID: "episode",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: "https://example.com/episode.mp3",
            languageCode: language,
            state: .completed,
            updatedAt: Date(timeIntervalSinceReferenceDate: updatedAt)
        )
        record.transcriptionEngineRawValue = engine
        return record
    }
}
