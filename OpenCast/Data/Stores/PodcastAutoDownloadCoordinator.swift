import Foundation
import SwiftData

final class PodcastAutoDownloadCoordinator {
    static let unlimitedBatchCap = 3
    private static let maximumConcurrentDownloads = DownloadKeepLimit.allCases.compactMap(\.maximumCount).max() ?? unlimitedBatchCap

    private let library: LibraryStore
    private let downloads: DownloadStore
    private let settings: DownloadSettingsStore
    private let currentNetworkPath: () async -> NetworkPathSnapshot
    private let now: () -> Date
    private var passTask: Task<Void, Never>?
    private var passGeneration = 0
    private var rerunRequested = false
    private var automaticDownloads: Set<String> = []
    private var deferredContext: ModelContext?
    // Live per-scene activity: a caller deciding across awaits whether its scene is active can act
    // on a stale answer. Passes run while any scene is active.
    private var sceneActivity: [UUID: Bool] = [:]
    private var hasRegisteredScene = false

    init(
        library: LibraryStore,
        downloads: DownloadStore,
        settings: DownloadSettingsStore,
        currentNetworkPath: @escaping () async -> NetworkPathSnapshot = NetworkPathObserver.currentPath,
        now: @escaping () -> Date = { .now }
    ) {
        self.library = library
        self.downloads = downloads
        self.settings = settings
        self.currentNetworkPath = currentNetworkPath
        self.now = now
    }

    @discardableResult
    func enableAutoDownload(
        forPodcastID podcastID: String,
        detectingAds: Bool = false,
        modelContext: ModelContext
    ) -> Bool {
        let wasEnabled = settings.autoDownloadsNewEpisodes(forPodcastID: podcastID)
        let watermark = wasEnabled ? effectiveWatermark(forPodcastID: podcastID) : initialWatermark(forPodcastID: podcastID)
        let saved = if detectingAds {
            settings.setDetectsAdsInNewEpisodes(
                true, forPodcastID: podcastID, downloadWatermark: watermark, modelContext: modelContext
            )
        } else {
            settings.setAutoDownloadsNewEpisodes(
                true, forPodcastID: podcastID, watermark: watermark, modelContext: modelContext
            )
        }
        if saved, !wasEnabled {
            schedulePass(modelContext: modelContext)
        }
        return saved
    }

    func schedulePass(modelContext: ModelContext) {
        guard isForeground else {
            return
        }
        guard passTask == nil else {
            rerunRequested = true
            return
        }

        passGeneration += 1
        let generation = passGeneration
        passTask = Task { [weak self] in
            await self?.runScheduledPasses(generation: generation, modelContext: modelContext)
            guard let self, passGeneration == generation else {
                return
            }
            passTask = nil
        }
    }

    func runPass(modelContext: ModelContext) async {
        schedulePass(modelContext: modelContext)
        await passTask?.value
    }

    func downloadStateChanged(episodeID: String) {
        guard automaticDownloads.contains(episodeID),
              downloads.record(for: episodeID)?.state != .downloading else { return }
        automaticDownloads.remove(episodeID)
        if let context = deferredContext {
            deferredContext = nil
            schedulePass(modelContext: context)
        }
    }

    var isForeground: Bool {
        hasRegisteredScene ? sceneActivity.values.contains(true) : true
    }

    func setScene(_ sceneID: UUID, isActive: Bool) {
        let wasForeground = isForeground
        hasRegisteredScene = true
        sceneActivity[sceneID] = isActive
        suspendIfLeftForeground(wasForeground)
    }

    func removeScene(_ sceneID: UUID) {
        let wasForeground = isForeground
        sceneActivity[sceneID] = nil
        suspendIfLeftForeground(wasForeground)
    }

    private func suspendIfLeftForeground(_ wasForeground: Bool) {
        if wasForeground, !isForeground {
            cancelPendingWork()
        }
    }

    /// A pass cancelled at its network check leaves every watermark in place, so the next pass
    /// picks the same episodes up.
    func cancelPendingWork() {
        passGeneration += 1
        passTask?.cancel()
        passTask = nil
        rerunRequested = false
        deferredContext = nil
    }

    /// A cancelled or superseded pass stops before touching the shared
    /// rerun flag, a watermark or a download.
    private func runScheduledPasses(generation: Int, modelContext: ModelContext) async {
        while isCurrent(generation) {
            rerunRequested = false
            await runPassOnce(generation: generation, modelContext: modelContext)
            guard rerunRequested else {
                return
            }
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        !Task.isCancelled && passGeneration == generation
    }

    private func runPassOnce(generation: Int, modelContext: ModelContext) async {
        deferredContext = nil
        var hasCandidates = false
        let asOf = now()
        for podcastID in enabledPodcastIDs() {
            guard let watermark = effectiveWatermark(forPodcastID: podcastID) else {
                // A missing watermark row heals at the newest release with
                // nothing downloaded.
                if let newest = library.newestReleasedEpisode(forPodcastID: podcastID, asOf: asOf)?.publishedAt {
                    settings.setAutoDownloadWatermark(newest, forPodcastID: podcastID, modelContext: modelContext)
                }
                continue
            }
            let released = library.releasedEpisodes(forPodcastID: podcastID, publishedAfter: watermark, asOf: asOf)
            if candidates(in: released).isEmpty {
                // Releases already downloaded by hand still move the
                // watermark, so deleting one later can't bring it back.
                advanceWatermark(forPodcastID: podcastID, past: released, modelContext: modelContext)
            } else {
                hasCandidates = true
            }
        }
        guard hasCandidates else {
            return
        }

        if settings.autoDownloadsRequireWiFi {
            let path = await currentNetworkPath()
            guard isCurrent(generation), path.allowsAutomaticDownloads else {
                return
            }
        }

        // Settings, the library and download records may have moved during
        // the network check; everything below is recomputed and runs in one
        // synchronous stretch, so each watermark moves with its starts.
        let startAsOf = now()
        // Bulk deletion and identity repair can drop records without individual state callbacks.
        automaticDownloads = automaticDownloads.filter { downloads.record(for: $0)?.state == .downloading }
        var detectAdsPodcastIDsByEpisodeID: [String: String] = [:]
        for podcastID in enabledPodcastIDs() {
            guard let watermark = effectiveWatermark(forPodcastID: podcastID) else {
                continue
            }
            let released = library.releasedEpisodes(forPodcastID: podcastID, publishedAfter: watermark, asOf: startAsOf)
            let batchCap = settings.resolvedKeepLimit(forPodcastID: podcastID).maximumCount ?? Self.unlimitedBatchCap
            let batch = candidates(in: released).prefix(batchCap)
            // Splitting a show across passes would skip releases sharing the new watermark.
            guard automaticDownloads.count + batch.count <= Self.maximumConcurrentDownloads else {
                deferredContext = modelContext
                break
            }
            let detectAdsAfter = settings.detectAdsAfter(forPodcastID: podcastID)
            for episode in batch {
                guard downloads.startDownload(for: episode, modelContext: modelContext) else { continue }
                automaticDownloads.insert(episode.episodeID)
                if let detectAdsAfter, let publishedAt = episode.publishedAt, publishedAt > detectAdsAfter {
                    detectAdsPodcastIDsByEpisodeID[episode.episodeID] = podcastID
                }
            }
            advanceWatermark(forPodcastID: podcastID, past: released, modelContext: modelContext)
        }
        // A completion lands in a later turn, so each marker is in place
        // before its download can finish.
        settings.addDetectAdsPendingMarkers(detectAdsPodcastIDsByEpisodeID, modelContext: modelContext)
    }

    private func enabledPodcastIDs() -> [String] {
        settings.autoDownloadPodcastIDs(in: library.activePodcastIDs)
    }

    private func effectiveWatermark(forPodcastID id: String) -> Date? {
        let watermark = settings.autoDownloadWatermark(forPodcastID: id)
        guard settings.autoDownloadOverride(forPodcastID: id) == nil,
              let enrolled = settings.defaultAutoDownloadSince else {
            return watermark
        }
        let subscribed = library.newEpisodeCutoffByFeedURL[id] ?? .distantPast
        return max(enrolled, subscribed, watermark ?? .distantPast)
    }

    private func candidates(in released: [EpisodeListItemSnapshot]) -> [EpisodeListItemSnapshot] {
        released.filter { $0.audioURL != nil && downloads.record(for: $0.episodeID) == nil }
    }

    private func advanceWatermark(
        forPodcastID podcastID: String,
        past released: [EpisodeListItemSnapshot],
        modelContext: ModelContext
    ) {
        guard let newest = released.first?.publishedAt else {
            return
        }
        settings.setAutoDownloadWatermark(newest, forPodcastID: podcastID, modelContext: modelContext)
    }

    private func initialWatermark(forPodcastID podcastID: String) -> Date {
        let asOf = now()
        guard let newest = library.newestReleasedEpisode(forPodcastID: podcastID, asOf: asOf)?.publishedAt else {
            return asOf
        }
        // A strict lower bound must include every episode tied for newest.
        return library.releasedEpisodes(forPodcastID: podcastID, publishedAfter: .distantPast, asOf: asOf)
            .lazy
            .compactMap(\.publishedAt)
            .first { $0 < newest } ?? .distantPast
    }
}
