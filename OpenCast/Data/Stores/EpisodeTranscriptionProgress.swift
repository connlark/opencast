import Foundation

struct EpisodeTranscriptionProgress: Sendable, Equatable {
    static let preparingModelText = "Preparing the speech model. This can take half a minute."

    var audioDuration: TimeInterval
    var completedDuration: TimeInterval
    var checkpointCount: Int
    var currentWindowIndex: Int?
    var currentText: String?
    var isPreparingModel = false

    var fractionCompleted: Double? {
        guard audioDuration > 0 else {
            return nil
        }
        return min(max(completedDuration / audioDuration, 0), 1)
    }
}
