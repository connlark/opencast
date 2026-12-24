nonisolated enum PauseShorteningError: Error {
    case noAudio
    case audioEndedEarly
    case restartedTooOften
}
