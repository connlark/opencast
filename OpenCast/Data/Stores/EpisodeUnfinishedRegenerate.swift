/// The cloud transcript was restored and the record reads completed; this in-memory note is the
/// only sign that its Regenerate is unfinished.
enum EpisodeUnfinishedRegenerate {
    case paused(engine: EpisodeTranscriptionEngine, hasCheckpoint: Bool)
    case failed
}
