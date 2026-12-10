/// A run overwrites the episode's completed transcript in place (one record per episode) from
/// its first write until it completes. Once a checkpoint lands in the prior transcript's own file,
/// no policy can put that transcript back.
nonisolated enum PriorCompletedTranscriptPolicy: Equatable, Sendable {
    /// The run replaces a local transcript outright; a stop leaves the run's own cancelled,
    /// interrupted or failed record. A cloud transcript was paid for, so a stop restores it and
    /// treats the partial as `.preserveKeepingInterruptedPartial` does.
    case discard
    /// Every stop before completion restores the prior transcript and
    /// deletes the run's partial (Improve Transcript).
    case preserve
    /// As `.preserve`, except a lifecycle or environmental interruption keeps a checkpointing
    /// run's partial on disk, so the next run over the same bytes, model and language resumes from
    /// its last checkpoint.
    case preserveKeepingInterruptedPartial
}
