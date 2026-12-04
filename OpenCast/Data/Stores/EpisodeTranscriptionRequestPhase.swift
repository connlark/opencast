enum EpisodeTranscriptionRequestPhase: Equatable {
    case downloading
    case preparingTranscript
    case transcribingWhisper
    case transcribingAppleSpeech
    case transcribingParakeet
    case completed
    case interrupted
    case cancelled
    case failed(String)

    static func transcribing(with engine: EpisodeTranscriptionEngine) -> Self {
        switch engine {
        case .whisper:
            .transcribingWhisper
        case .appleSpeech:
            .transcribingAppleSpeech
        case .parakeet:
            .transcribingParakeet
        }
    }

    var isTerminal: Bool {
        switch self {
        case .completed, .interrupted, .cancelled, .failed:
            true
        case .downloading, .preparingTranscript, .transcribingWhisper, .transcribingAppleSpeech,
             .transcribingParakeet:
            false
        }
    }
}
