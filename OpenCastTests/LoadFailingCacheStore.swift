import Foundation
import OpenCastCore
import Synchronization
@testable import OpenCast

final class LoadFailingCacheStore: LocalLibraryCacheStore {
    private let recovery: LocalLibraryCacheSnapshot?
    private let hasFailed = Mutex(false)

    init(recoveringWith recovery: LocalLibraryCacheSnapshot? = nil) {
        self.recovery = recovery
    }

    func loadLibrary(activePodcastIDs: Set<String>) async throws -> LocalLibraryCacheSnapshot {
        let failedPreviously = hasFailed.withLock { failed in
            defer { failed = true }
            return failed
        }
        if failedPreviously, let recovery { return recovery }
        throw AppModelLibraryLoadFailure()
    }

    func allRefreshLogs() async throws -> [RefreshLogSnapshot] { [] }

    func episodeDetail(episodeID: String) async throws -> EpisodeDetailSnapshot? { nil }

    func showNotesHTMLByEpisodeID(activePodcastIDs: Set<String>) async throws -> [String: String] { [:] }

    func upsertCache(from snapshot: FeedSnapshot, refreshedAt: Date) async throws {}

    func updateEpisodeArtworkPreview(
        _ preview: ArtworkPreview,
        episodeID: String,
        artworkURL: String?
    ) async throws {}

    func updatePodcastArtworkPreview(
        _ preview: ArtworkPreview,
        feedURL: String,
        artworkURL: String?
    ) async throws {}

    func insertRefreshLog(_ log: RefreshLogSnapshot, prunedTo retentionLimit: Int) async throws {}

    func feedValidators(forPodcastID podcastID: String) async throws -> FeedValidators? { nil }

    func updateFeedValidators(_ validators: FeedValidators, forPodcastID podcastID: String) async throws {}

    func cachedEpisodes(forPodcastID podcastID: String) async throws -> [EpisodeListItemSnapshot] { [] }

    func deleteEpisodes(episodeIDs: [String]) async throws {}

    func deleteCache(forPodcastID podcastID: String) async throws {}

    func deleteAllLocalCache() async throws {}

    func replaceNotificationFeedHealth(_ records: [NotificationFeedHealthRecord]) async throws {}

    func notificationFeedHealthByFeedURL() async throws -> [String: NotificationFeedHealth] { [:] }

    func hasCompletedLegacyImport() async throws -> Bool { true }

    func importLegacyCache(
        podcasts: [PodcastCacheSnapshot],
        episodes: [EpisodeDetailSnapshot],
        refreshLogs: [RefreshLogSnapshot]
    ) async throws {}
}

private struct AppModelLibraryLoadFailure: LocalizedError {
    var errorDescription: String? { "Simulated library load failure" }
}
