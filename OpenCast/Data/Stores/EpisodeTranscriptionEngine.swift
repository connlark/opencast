import Foundation

enum EpisodeTranscriptionEngine: String, Codable, Sendable, Equatable {
    case whisper
    case appleSpeech
    case parakeet

    var resumesAtCheckpoint: Bool {
        switch self {
        case .whisper, .parakeet:
            true
        case .appleSpeech:
            false
        }
    }
}
