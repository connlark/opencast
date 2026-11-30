import Foundation
import OpenCastAnalysis

extension PlaylistBuilderSession {
    func canSave(_ id: PlaylistBuilderSessionDraft.ID) -> Bool {
        guard let draft = drafts.first(where: { $0.id == id }),
              !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return false
        }
        switch draft.content {
        case .manual(let episodes):
            return !episodes.isEmpty
        case .smart(let rule, let namedShows, _):
            return savableRule(rule, namedShows: namedShows) != nil
        }
    }

    /// The rule narrowed to the shows followed now, priority shows included, and normalized;
    /// `nil` when it named shows and none is left.
    func savableRule(_ rule: PlaylistRule, namedShows: Bool) -> PlaylistRule? {
        let followed = Set(dependencies.library.uniqueSubscriptions.map(\.feedURL))
        var savable = rule
        savable.priorityPodcastIDs = rule.priorityPodcastIDs?.filter { followed.contains($0) }
        if namedShows {
            let kept = (rule.podcastIDs ?? []).filter { followed.contains($0) }
            guard !kept.isEmpty else {
                return nil
            }
            savable.podcastIDs = kept
        }
        return savable.normalized()
    }

    func matchCount(of rule: PlaylistRule, namedShows: Bool) -> Int {
        savableRule(rule, namedShows: namedShows).map { preview($0, limit: 0).total } ?? 0
    }

    /// What the saved playlist would list now, evaluated as the playlist itself is.
    func preview(_ rule: PlaylistRule, limit: Int) -> PlaylistBuilderRulePreview {
        let library = dependencies.library
        let episodes = SmartPlaylistEvaluator.make(
            rule: rule,
            library: library,
            downloadRecords: dependencies.downloadRecords(),
            now: library.newEpisodeReferenceDate
        )
        return PlaylistBuilderRulePreview(episodes: Array(episodes.prefix(limit)), total: episodes.count)
    }

    /// `nil` for a rule with a clause that is not one of the app's presets.
    static func content(
        of content: Engine.Draft.Content,
        in library: PlaylistBuilderAppLibrary?,
        matchesNow: Int?
    ) -> PlaylistBuilderSessionDraft.Content? {
        switch content {
        case .manual(let refs):
            var seen = Set<String>()
            let episodes = refs
                .compactMap { library?.episode($0) }
                .filter { seen.insert($0.episodeID).inserted }
            return .manual(episodes)
        case .smart(let rule):
            // Every named show stays in the draft: Save keeps the ones still followed then.
            let named = Set(((rule.shows ?? []) + rule.priorityShows).map(\.podcastID))
            guard let mapped = PlaylistRule(rule, followed: named) else {
                return nil
            }
            return .smart(rule: mapped, namedShows: rule.shows != nil, matchesNow: matchesNow ?? 0)
        }
    }

    static func moving(
        _ episodes: [EpisodeListItemSnapshot],
        from source: IndexSet,
        to destination: Int
    ) -> [EpisodeListItemSnapshot]? {
        guard let first = source.first, let last = source.last,
              first >= 0, last < episodes.count,
              (0...episodes.count).contains(destination)
        else {
            return nil
        }
        let moved = source.map { episodes[$0] }
        var reordered = episodes
        for offset in source.reversed() {
            reordered.remove(at: offset)
        }
        reordered.insert(contentsOf: moved, at: destination - source.count(where: { $0 < destination }))
        return reordered
    }
}
