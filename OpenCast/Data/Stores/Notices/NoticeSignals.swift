import Foundation

struct NoticeSignals {
    let now: Date
    let transcriptionChoice: TranscriptionModelChoice
    let prefersAppleSpeech: Bool
    let isAccurateInstalled: Bool
    let isAccurateOperationRunning: Bool
    /// SwiftData models: read them before awaiting anything.
    let transcripts: [EpisodeTranscriptRecord]
    let freeSpace: () async -> Int64?
}
