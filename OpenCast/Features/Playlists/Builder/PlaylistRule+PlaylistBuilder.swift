import OpenCastAnalysis

nonisolated extension PlaylistRule {
    /// `nil` when a clause is not one of the app's presets, or when the rule named shows and none
    /// of them is in `followed`.
    init?(_ rule: PlaylistBuilderSmartRule<PlaylistBuilderShowRef>, followed: Set<String>) {
        let length = PlaylistRuleLengthPreset.matching(
            minimumMinutes: rule.minimumMinutes,
            maximumMinutes: rule.maximumMinutes
        )
        guard let length, Self.agePresets.contains(rule.maximumAgeDays), Self.limitPresets.contains(rule.limit) else {
            return nil
        }
        var podcastIDs: [String]?
        if let shows = rule.shows {
            let kept = shows.map(\.podcastID).filter(followed.contains)
            guard !kept.isEmpty else {
                return nil
            }
            podcastIDs = kept
        }
        let priorityPodcastIDs = rule.priorityShows.map(\.podcastID).filter(followed.contains)
        let status: PodcastEpisodeFilter = switch rule.state {
        case nil: .all
        case .unplayed?: .unplayed
        case .inProgress?: .inProgress
        case .played?: .played
        }
        self = PlaylistRule(
            podcastIDs: podcastIDs,
            priorityPodcastIDs: priorityPodcastIDs.isEmpty ? nil : priorityPodcastIDs,
            status: status,
            minimumMinutes: length.minimumMinutes,
            maximumMinutes: length.maximumMinutes,
            maximumAgeDays: rule.maximumAgeDays,
            sortOrder: PodcastEpisodeSortOrder(rule.sort),
            limit: rule.limit
        ).normalized()
    }
}
