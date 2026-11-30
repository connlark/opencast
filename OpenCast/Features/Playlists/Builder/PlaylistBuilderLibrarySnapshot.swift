import Foundation
import OpenCastAnalysis

nonisolated struct PlaylistBuilderLibrarySnapshot: Sendable {
    nonisolated struct Show: Sendable {
        let podcastID: String
        let title: String
        let author: String?
        let languageCode: String?
        let descriptionHTML: String?
    }

    let shows: [Show]
    let episodes: [EpisodeListItemSnapshot]
    /// Absent is unplayed.
    let states: [String: PlaylistBuilderListeningState]
    let playlists: [PlaylistSummary]
    /// Gregorian, in the device's time zone: tool dates are ISO days.
    let calendar: Calendar

    @MainActor
    static func capture(library: LibraryStore, playlists: PlaylistStore) -> PlaylistBuilderLibrarySnapshot {
        let shows = library.uniqueSubscriptions.map { subscription in
            let cached = library.podcastCache(for: subscription.feedURL)
            return Show(
                podcastID: subscription.feedURL,
                title: subscription.title,
                author: cached?.author ?? subscription.author,
                languageCode: cached?.languageCode,
                descriptionHTML: cached?.summary
            )
        }
        let episodes = library.episodes
        var states: [String: PlaylistBuilderListeningState] = [:]
        for episode in episodes {
            let progress = library.progressSummary(for: episode)
            if progress.isCompleted {
                states[episode.episodeID] = .played
            } else if progress.hasVisibleProgress {
                states[episode.episodeID] = .inProgress
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return PlaylistBuilderLibrarySnapshot(
            shows: shows,
            episodes: episodes,
            states: states,
            playlists: playlists.playlists,
            calendar: calendar
        )
    }
}
