import Foundation

nonisolated enum PlaylistBuilderSmartRuleWording {
    private static let daysInAYear = 365

    static func sentence(for rule: PlaylistRule, titles: [String: String]) -> String {
        let episodes = episodesWords(rule.status)
        let details = [lengthWords(rule), showsWords(rule, titles: titles), recencyWords(rule)].compactMap(\.self)
        let sort = sortWords(rule.sortOrder)
        let ruleSentence = if let limit = rule.limit {
            PlaylistBuilderCopy.limitedRuleSentence(limit: limit, sort: sort, episodes: episodes, details: details)
        } else {
            PlaylistBuilderCopy.ruleSentence(episodes: episodes, details: details, sort: sort)
        }
        guard let comesFirst = comesFirstSentence(rule, titles: titles) else {
            return ruleSentence
        }
        return "\(ruleSentence) \(comesFirst)"
    }

    static func line(for rule: PlaylistRule) -> String {
        let takesNewEpisodes = rule.status == .unplayed || rule.status == .all
        return takesNewEpisodes && (rule.sortOrder == .newestFirst || rule.limit == nil)
            ? PlaylistBuilderCopy.newEpisodesJoin
            : PlaylistBuilderCopy.keepsItselfUpToDate
    }

    private static func episodesWords(_ status: PodcastEpisodeFilter) -> String {
        switch status {
        case .all, .downloaded:
            PlaylistBuilderCopy.ruleEpisodes
        case .unplayed:
            PlaylistBuilderCopy.ruleUnplayedEpisodes
        case .inProgress:
            PlaylistBuilderCopy.ruleEpisodesInProgress
        case .played:
            PlaylistBuilderCopy.rulePlayedEpisodes
        }
    }

    private static func lengthWords(_ rule: PlaylistRule) -> String? {
        switch (rule.minimumMinutes, rule.maximumMinutes) {
        case let (minimum?, maximum?):
            return PlaylistBuilderCopy.lengthBetween(minimum, maximum)
        case let (minimum?, nil):
            return PlaylistBuilderCopy.lengthOrMore(minimum)
        case let (nil, maximum?):
            return PlaylistBuilderCopy.lengthUnder(maximum)
        case (nil, nil):
            return nil
        }
    }

    private static func showsWords(_ rule: PlaylistRule, titles: [String: String]) -> String {
        guard let podcastIDs = rule.podcastIDs else {
            return PlaylistBuilderCopy.ruleFromAllYourShows
        }
        if podcastIDs.count == 1, let title = titles[podcastIDs[0]] {
            return PlaylistBuilderCopy.ruleFromShow(title)
        }
        return PlaylistBuilderCopy.ruleFromTheseShows(podcastIDs.count)
    }

    private static func recencyWords(_ rule: PlaylistRule) -> String? {
        guard let days = rule.maximumAgeDays else {
            return nil
        }
        return days == daysInAYear ? PlaylistBuilderCopy.ruleFromTheLastYear : PlaylistBuilderCopy.fromTheLastDays(days)
    }

    private static func sortWords(_ order: PodcastEpisodeSortOrder) -> String {
        switch order {
        case .newestFirst:
            PlaylistBuilderCopy.ruleNewest
        case .oldestFirst:
            PlaylistBuilderCopy.ruleOldest
        case .longestFirst:
            PlaylistBuilderCopy.ruleLongest
        case .shortestFirst:
            PlaylistBuilderCopy.ruleShortest
        }
    }

    private static func comesFirstSentence(_ rule: PlaylistRule, titles: [String: String]) -> String? {
        guard let podcastIDs = rule.priorityPodcastIDs, !podcastIDs.isEmpty else {
            return nil
        }
        if podcastIDs.count == 1, let title = titles[podcastIDs[0]] {
            return PlaylistBuilderCopy.ruleShowComesFirst(title)
        }
        return PlaylistBuilderCopy.ruleShowsComeFirst(podcastIDs.count)
    }
}
