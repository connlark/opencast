import OpenCastAnalysis

nonisolated extension PlaylistBuilderSmartRule where ShowRef == PlaylistBuilderShowRef {
    /// Leaves out the Downloaded Only clause and every show not in `followed`; `nil` when the rule
    /// named shows and none of them is left.
    init?(_ rule: PlaylistRule, followed: Set<String>) {
        let rule = rule.normalized()
        var shows: [PlaylistBuilderShowRef]?
        if let podcastIDs = rule.podcastIDs {
            let kept = podcastIDs.filter(followed.contains)
            guard !kept.isEmpty else {
                return nil
            }
            shows = kept.map { PlaylistBuilderShowRef(podcastID: $0) }
        }
        let state: PlaylistBuilderListeningState? = switch rule.status {
        case .all, .downloaded: nil
        case .unplayed: .unplayed
        case .inProgress: .inProgress
        case .played: .played
        }
        self.init(
            shows: shows,
            priorityShows: (rule.priorityPodcastIDs ?? [])
                .filter(followed.contains)
                .map { PlaylistBuilderShowRef(podcastID: $0) },
            state: state,
            minimumMinutes: rule.minimumMinutes,
            maximumMinutes: rule.maximumMinutes,
            maximumAgeDays: rule.maximumAgeDays,
            sort: PlaylistBuilderSort(rule.sortOrder),
            limit: rule.limit
        )
    }
}
