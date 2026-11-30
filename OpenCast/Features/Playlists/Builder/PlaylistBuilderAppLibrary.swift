import Foundation
import OpenCastAnalysis

nonisolated struct PlaylistBuilderAppLibrary: PlaylistBuilderLibrary {
    typealias ShowRef = PlaylistBuilderShowRef
    typealias EpisodeRef = PlaylistBuilderEpisodeRef
    typealias Row = PlaylistBuilderEpisode<ShowRef, EpisodeRef>
    typealias Page = PlaylistBuilderEpisodePage<ShowRef, EpisodeRef>
    typealias Query = PlaylistBuilderEpisodeQuery<ShowRef>

    let snapshot: PlaylistBuilderLibrarySnapshot
    let cache: any LocalLibraryCacheStore
    let followedPodcastIDs: Set<String>
    let episodeIndexByID: [String: Int]
    private let episodeIndexByRef: [EpisodeRef: Int]
    private let showIndexByPodcastID: [String: Int]
    private let evaluate: @MainActor @Sendable (PlaylistRule, Int) -> PlaylistBuilderRulePreview

    init(
        snapshot: PlaylistBuilderLibrarySnapshot,
        cache: any LocalLibraryCacheStore,
        preview: @escaping @MainActor @Sendable (PlaylistRule, Int) -> PlaylistBuilderRulePreview
    ) {
        self.snapshot = snapshot
        self.cache = cache
        evaluate = preview
        followedPodcastIDs = Set(snapshot.shows.map(\.podcastID))
        showIndexByPodcastID = Dictionary(
            snapshot.shows.enumerated().map { ($1.podcastID, $0) }
        ) { first, _ in first }
        episodeIndexByID = Dictionary(
            snapshot.episodes.enumerated().map { ($1.episodeID, $0) }
        ) { first, _ in first }
        episodeIndexByRef = Dictionary(
            snapshot.episodes.enumerated().map { (EpisodeRef(podcastID: $1.podcastID, episodeID: $1.episodeID), $0) }
        ) { first, _ in first }
    }

    func episode(_ ref: EpisodeRef) -> EpisodeListItemSnapshot? {
        episodeIndexByRef[ref].map { snapshot.episodes[$0] }
    }

    func show(_ ref: ShowRef) -> PlaylistBuilderLibrarySnapshot.Show? {
        showIndexByPodcastID[ref.podcastID].map { snapshot.shows[$0] }
    }

    func shows() async -> [PlaylistBuilderShow<ShowRef>] {
        var episodeCounts: [String: Int] = [:]
        var unplayedCounts: [String: Int] = [:]
        var newestDates: [String: Date] = [:]
        for episode in snapshot.episodes {
            episodeCounts[episode.podcastID, default: 0] += 1
            if state(of: episode) == .unplayed {
                unplayedCounts[episode.podcastID, default: 0] += 1
            }
            if let publishedAt = episode.publishedAt, newestDates[episode.podcastID].map({ publishedAt > $0 }) ?? true {
                newestDates[episode.podcastID] = publishedAt
            }
        }
        return snapshot.shows.map { show in
            PlaylistBuilderShow(
                ref: ShowRef(podcastID: show.podcastID),
                title: Self.droppingOwnIdentifiers(of: show, from: show.title),
                author: show.author.map { Self.droppingOwnIdentifiers(of: show, from: $0) },
                categories: [],
                language: show.languageCode.map { Self.droppingOwnIdentifiers(of: show, from: $0) },
                episodeCount: episodeCounts[show.podcastID] ?? 0,
                unplayedCount: unplayedCounts[show.podcastID] ?? 0,
                newest: newestDates[show.podcastID].flatMap { day(of: $0) },
                about: show.descriptionHTML.map { Self.droppingOwnIdentifiers(of: show, from: Self.about(fromHTML: $0)) } ?? ""
            )
        }
    }

    func episodes(_ query: Query) async -> Page {
        var found = snapshot.episodes.filter(matcher(query))
        if query.sort != .newest {
            let sortOrder = PodcastEpisodeSortOrder(query.sort)
            found.sort { sortOrder.areInIncreasingOrder($0, $1) }
        }
        let page = Array(paged(found, query))
        var abouts: [String: String] = [:]
        if query.includesAbout {
            abouts = await aboutTexts(for: page, maximumCharacters: Self.shortTextSourceCharacters)
        }
        return Page(rows: page.map { row($0, about: abouts[$0.episodeID]) }, total: found.count)
    }

    func details(_ episodes: [EpisodeRef]) async -> [Row] {
        let found = episodes.compactMap { episode($0) }
        let abouts = await aboutTexts(for: found, maximumCharacters: Self.longTextSourceCharacters)
        return found.map { row($0, about: abouts[$0.episodeID]) }
    }

    func playlists() async -> [PlaylistBuilderExistingPlaylist<ShowRef>] {
        snapshot.playlists.compactMap { playlist -> PlaylistBuilderExistingPlaylist<ShowRef>? in
            let name = Self.droppingOwnIdentifiers(of: playlist, from: playlist.name)
            return switch playlist.kind {
            case .manual:
                PlaylistBuilderExistingPlaylist<ShowRef>(name: name, kind: .manual(episodeCount: playlist.itemCount))
            case .smart:
                playlist.rule
                    .flatMap { PlaylistBuilderSmartRule<ShowRef>($0, followed: followedPodcastIDs) }
                    .map { PlaylistBuilderExistingPlaylist<ShowRef>(name: name, kind: .smart($0)) }
            }
        }
    }

    func preview(_ rule: PlaylistBuilderSmartRule<ShowRef>, limit: Int) async -> Page {
        guard let savedRule = PlaylistRule(rule, followed: followedPodcastIDs) else {
            return Page(rows: [], total: 0)
        }
        let selected = await evaluate(savedRule, limit)
        let held = selected.episodes.filter { episode(EpisodeRef(podcastID: $0.podcastID, episodeID: $0.episodeID)) != nil }
        return Page(rows: held.prefix(max(0, limit)).map { row($0, about: nil) }, total: selected.total)
    }

    func row(_ episode: EpisodeListItemSnapshot, about: String?) -> Row {
        Row(
            ref: EpisodeRef(podcastID: episode.podcastID, episodeID: episode.episodeID),
            show: ShowRef(podcastID: episode.podcastID),
            title: Self.droppingOwnIdentifiers(of: episode, from: episode.title),
            day: episode.publishedAt.flatMap { day(of: $0) },
            minutes: sanitizedDuration(episode.duration).flatMap { Int(exactly: ($0 / 60).rounded(.down)) },
            state: state(of: episode),
            about: about.map { Self.droppingOwnIdentifiers(of: episode, from: $0) }
        )
    }

    func paged<Element>(_ rows: [Element], _ query: Query) -> ArraySlice<Element> {
        rows.dropFirst(max(0, query.offset)).prefix(max(0, query.limit))
    }

    func matcher(_ query: Query) -> (EpisodeListItemSnapshot) -> Bool {
        let shows = query.shows.map { Set($0.map(\.podcastID)) }
        let minimumDuration = query.minimumMinutes.map { TimeInterval($0) * 60 }
        let maximumDuration = query.maximumMinutes.map { TimeInterval($0) * 60 }
        // A day that cannot be resolved matches nothing.
        let earliest = query.publishedAfter.map { start(of: $0) ?? .distantFuture }
        let latest = query.publishedBefore.map { start(of: $0) ?? .distantPast }
        return { episode in
            if let shows, !shows.contains(episode.podcastID) {
                return false
            }
            if minimumDuration != nil || maximumDuration != nil {
                guard let duration = sanitizedDuration(episode.duration) else {
                    return false
                }
                if let minimumDuration, duration < minimumDuration {
                    return false
                }
                if let maximumDuration, duration >= maximumDuration {
                    return false
                }
            }
            if earliest != nil || latest != nil {
                guard let publishedAt = episode.publishedAt else {
                    return false
                }
                if let earliest, publishedAt < earliest {
                    return false
                }
                if let latest, publishedAt.timeIntervalSinceReferenceDate >= latest.timeIntervalSinceReferenceDate {
                    return false
                }
            }
            if let wanted = query.state, state(of: episode) != wanted {
                return false
            }
            return true
        }
    }

    private func state(of episode: EpisodeListItemSnapshot) -> PlaylistBuilderListeningState {
        snapshot.states[episode.episodeID] ?? .unplayed
    }

    private func day(of date: Date) -> PlaylistBuilderDay? {
        guard date.timeIntervalSinceReferenceDate.isFinite else {
            return nil
        }
        let parts = snapshot.calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let dayOfMonth = parts.day else {
            return nil
        }
        return PlaylistBuilderDay(year: year, month: month, day: dayOfMonth)
    }

    /// From noon, because some time zones skip a day's midnight.
    private func start(of day: PlaylistBuilderDay) -> Date? {
        snapshot.calendar
            .date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
            .map { snapshot.calendar.startOfDay(for: $0) }
    }
}
