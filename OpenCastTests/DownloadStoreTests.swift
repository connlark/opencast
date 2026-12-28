import Foundation
import Observation
import OpenCastCore
import OpenCastPlayback
import OpenCastTranscription
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Episode downloads")
struct DownloadStoreTests {
    @Test("Download store completes progress and deletes local files")
    func downloadStoreCompletesProgressAndDeletesLocalFiles() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloader = ChunkedEpisodeAudioDownloader(chunks: [Data("abc".utf8), Data("def".utf8)])
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "download-complete")

        store.startDownload(for: episode, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(store.record(for: episode.episodeID))
        let relativePath = try #require(record.localRelativePath)
        #expect(record.state == .completed)
        #expect(record.bytesReceived == 6)
        #expect(record.bytesExpected == 6)
        #expect(fileStore.fileExists(relativePath: relativePath))

        store.deleteDownload(record, modelContext: context)

        #expect(store.record(for: episode.episodeID) == nil)
        #expect(try context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).isEmpty)
        #expect(fileStore.fileExists(relativePath: relativePath) == false)
    }

    @Test("record(for:) registers Observation dependencies even with no record")
    func recordLookupRegistersObservationWithoutRecord() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloader = ChunkedEpisodeAudioDownloader(chunks: [Data("abc".utf8)])
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "observation-nil-lookup")

        try await confirmation("nil lookup invalidates when the record appears") { invalidated in
            withObservationTracking {
                #expect(store.record(for: episode.episodeID) == nil)
            } onChange: {
                invalidated()
            }
            store.startDownload(for: episode, modelContext: context)
            try await store.waitForDownload(episodeID: episode.episodeID)
        }

        let record = try #require(store.record(for: episode.episodeID))
        await confirmation("lookup invalidates when the record is deleted") { invalidated in
            withObservationTracking {
                _ = store.record(for: episode.episodeID)
            } onChange: {
                invalidated()
            }
            store.deleteDownload(record, modelContext: context)
        }
        #expect(store.record(for: episode.episodeID) == nil)
    }

    @Test("ensureCompletedDownload returns a completed record and self-heals a missing file")
    func ensureCompletedDownloadSelfHealsMissingFile() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloader = ChunkedEpisodeAudioDownloader(chunks: [Data("abc".utf8)])
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "ensure-missing-file")

        store.startDownload(for: episode, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)
        let record = try #require(store.record(for: episode.episodeID))
        #expect(record.state == .completed)

        let ensured = try await store.ensureCompletedDownload(
            for: episode,
            modelContext: context,
            onWaitStarted: { try Task.checkCancellation() }
        )
        #expect(ensured === record)

        let relativePath = try #require(record.localRelativePath)
        try FileManager.default.removeItem(at: fileStore.fileURL(relativePath: relativePath))

        await #expect(throws: DownloadStore.CompletedDownloadError.fileMissing) {
            _ = try await store.ensureCompletedDownload(
                for: episode,
                modelContext: context,
                onWaitStarted: { try Task.checkCancellation() }
            )
        }
        #expect(store.record(for: episode.episodeID)?.state == .missing)
    }

    @Test("ensureCompletedDownload throws instead of spinning when setup persistently fails")
    func ensureCompletedDownloadThrowsOnPersistentSetupFailure() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        // A base directory under a regular file makes every directory setup fail.
        let blockerURL = temporaryDirectory.appending(path: "blocker")
        try Data("not a directory".utf8).write(to: blockerURL, options: .atomic)
        let fileStore = EpisodeDownloadFileStore(
            baseDirectory: blockerURL.appending(path: "base", directoryHint: .isDirectory)
        )
        let store = DownloadStore(fileStore: fileStore)
        let episode = makeEpisode(episodeID: "ensure-setup-failure")

        await #expect(throws: DownloadStore.CompletedDownloadError.self) {
            _ = try await store.ensureCompletedDownload(
                for: episode,
                modelContext: context,
                onWaitStarted: { try Task.checkCancellation() }
            )
        }
        #expect(store.record(for: episode.episodeID) == nil)
        #expect(store.lastErrorMessage(for: episode.episodeID) != nil)
    }

    @Test("ensureCompletedDownload restarts a download whose task an episode re-key orphaned", .timeLimit(.minutes(1)))
    func ensureCompletedDownloadRestartsOrphanedDownload() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloader = ChunkedEpisodeAudioDownloader(chunks: [Data("abc".utf8)])
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "ensure-rekeyed")

        store.startDownload(for: makeEpisode(episodeID: "ensure-before-rekey"), modelContext: context)
        try store.migrateEpisodeSidecars(
            from: "ensure-before-rekey",
            to: episode.episodeID,
            canonicalPodcastID: episode.podcastID,
            modelContext: context
        )
        try #require(store.record(for: episode.episodeID)?.state == .downloading)

        let ensured = try await store.ensureCompletedDownload(
            for: episode,
            modelContext: context,
            onWaitStarted: { try Task.checkCancellation() }
        )

        #expect(ensured.state == .completed)
        #expect(ensured.bytesReceived == 3)
    }

    @Test("Cancel removes the download record and partial file")
    func cancelRemovesRecordAndPartialFile() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let store = DownloadStore(downloader: HangingEpisodeAudioDownloader(), fileStore: fileStore)
        let episode = makeEpisode(episodeID: "download-cancel")

        store.startDownload(for: episode, modelContext: context)
        #expect(await waitUntil { store.byteProgress(for: episode.episodeID)?.bytesReceived == 7 })

        store.cancelDownload(episodeID: episode.episodeID, modelContext: context)

        #expect(store.record(for: episode.episodeID) == nil)
        #expect(try context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).isEmpty)
        let relativePath = fileStore.relativePath(
            episodeID: episode.episodeID,
            sourceAudioURL: URL(string: episode.audioURL!)!
        )
        #expect(fileStore.fileExists(relativePath: relativePath) == false)
    }

    @Test("Active progress stays in memory until a durable transition")
    func activeProgressDoesNotSaveEveryTick() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let store = DownloadStore(
            downloader: HangingEpisodeAudioDownloader(),
            fileStore: fileStore
        )
        let episode = makeEpisode(episodeID: "transient-download-progress")

        store.startDownload(for: episode, modelContext: context)
        #expect(await waitUntil { store.byteProgress(for: episode.episodeID)?.bytesReceived == 7 })

        let record = try #require(store.record(for: episode.episodeID))
        #expect(record.bytesReceived == 0)
        #expect(store.byteProgress(for: episode.episodeID)?.bytesExpected == 100)
        #expect(context.hasChanges == false)

        store.cancelDownload(episodeID: episode.episodeID, modelContext: context)
    }

    @Test("Reconcile marks interrupted and missing downloads")
    func reconcileMarksInterruptedAndMissingDownloads() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let store = DownloadStore(fileStore: fileStore)
        let sourceURL = URL(string: "https://example.com/audio.mp3")!

        context.insert(
            EpisodeDownloadRecord(
                episodeID: "interrupted",
                podcastID: "https://example.com/feed.xml",
                sourceAudioURL: sourceURL.absoluteString,
                localRelativePath: fileStore.relativePath(episodeID: "interrupted", sourceAudioURL: sourceURL),
                state: .downloading
            )
        )
        context.insert(
            EpisodeDownloadRecord(
                episodeID: "missing",
                podcastID: "https://example.com/feed.xml",
                sourceAudioURL: sourceURL.absoluteString,
                localRelativePath: fileStore.relativePath(episodeID: "missing", sourceAudioURL: sourceURL),
                state: .completed,
                bytesReceived: 100,
                bytesExpected: 100
            )
        )
        try context.save()

        await store.load(modelContext: context)

        #expect(store.record(for: "interrupted")?.state == .failed)
        #expect(store.record(for: "interrupted")?.errorMessage == EpisodeDownloadError.interrupted.localizedDescription)
        #expect(store.record(for: "missing")?.state == .missing)
        #expect(store.record(for: "missing")?.errorMessage == EpisodeDownloadError.missingDownloadedFile.localizedDescription)
    }

    @Test("URLSession downloader can copy a local file without network")
    func urlSessionDownloaderCopiesLocalFile() async throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        let sourceURL = temporaryDirectory.appending(path: "source.mp3")
        let destinationURL = temporaryDirectory.appending(path: "destination.partial")
        let data = Data("local audio data".utf8)
        try data.write(to: sourceURL)
        let downloader = URLSessionEpisodeAudioDownloader()
        var progressEvents: [(Int64, Int64?)] = []

        try await downloader.download(
            from: sourceURL,
            to: destinationURL,
            resume: nil,
            onResponseMetadata: { _ in },
            progress: { bytesReceived, bytesExpected in
                progressEvents.append((bytesReceived, bytesExpected))
            }
        )

        #expect(try Data(contentsOf: destinationURL) == data)
        #expect(progressEvents.last?.0 == Int64(data.count))
        #expect(progressEvents.last?.1 == Int64(data.count))
    }

    @Test("Clever Speed prefers a completed download on play and restore")
    func primaryPlaybackPrefersCompletedDownload() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloadStore = DownloadStore(fileStore: fileStore)
        let appModel = OpenCastAppModel(
            library: LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory()),
            downloads: downloadStore
        )
        let episode = makeEpisode(episodeID: "playback-policy")
        _ = try insertFeedAndDownload(
            feedURL: episode.podcastID, episodeID: episode.episodeID, fileStore: fileStore, context: context
        )
        try context.save()
        await appModel.library.load(modelContext: context)
        await downloadStore.load(modelContext: context)
        let downloadRecord = try #require(downloadStore.record(for: episode.episodeID))

        let streamEpisode = try appModel.resolvedPlaybackEpisode(for: episode, source: .stream, modelContext: context)
        let downloadedEpisode = try appModel.resolvedPlaybackEpisode(
            for: episode,
            source: .downloaded(downloadRecord),
            modelContext: context
        )

        #expect(streamEpisode.audioURL?.absoluteString == episode.audioURL)
        #expect(downloadedEpisode.audioURL?.isFileURL == true)
        #expect(downloadedEpisode.title == episode.title)
        #expect(downloadedEpisode.artworkURL?.absoluteString == episode.artworkURL)

        defer { appModel.playback.unload() }
        // Local resume must survive past the feed estimate until the file's duration is known.
        try appModel.playback.load(downloadedEpisode, startPosition: 90)
        #expect(appModel.playback.position == 90)
        try #require(appModel.setPauseShorteningEnabled(true, modelContext: context))
        try appModel.playEpisode(episode, presentsNowPlaying: false, modelContext: context)
        #expect(appModel.playback.currentItemSourceIdentity?.assetURL == downloadedEpisode.audioURL)
        #expect(appModel.playback.progressiveDownload == nil)

        appModel.playback.unload()
        appModel.restorePreviousPlaybackIfAvailable(modelContext: context)
        #expect(appModel.playback.currentItemSourceIdentity?.assetURL == downloadedEpisode.audioURL)
        #expect(appModel.playback.progressiveDownload == nil)
    }

    @Test("Download completion switches the current episode even while backgrounded", arguments: [true, false])
    func downloadCompletionSwitchesCurrentEpisode(isSceneActive: Bool) async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(
            downloader: ChunkedEpisodeAudioDownloader(chunks: [Data("audio".utf8)]),
            fileStore: EpisodeDownloadFileStore(baseDirectory: directory)
        )
        let appModel = OpenCastAppModel(
            library: LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory()),
            downloads: store,
            allowsAutomaticFeedRefresh: false
        )
        defer { appModel.playback.unload() }
        appModel.isSceneActive = isSceneActive
        let episode = makeEpisode(episodeID: "download-during-playback")
        let stream = try appModel.resolvedPlaybackEpisode(for: episode, source: .stream, modelContext: context)
        try appModel.playback.load(stream, startPosition: 27)
        appModel.playback.setRate(1.5)
        appModel.playback.setSleepTimer(mode: .endOfEpisode)

        store.startDownload(for: episode, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(store.record(for: episode.episodeID))
        #expect(appModel.playback.currentItemSourceIdentity?.assetURL == store.localFileURL(for: record))
        #expect(appModel.playback.position == 27)
        #expect(appModel.playback.rate == 1.5)
        #expect(appModel.playback.sleepTimerMode == .endOfEpisode)
        #expect(!appModel.isNowPlayingPresented)
    }

    @Test("Another episode's completed download does not replace current playback")
    func downloadCompletionDoesNotReplaceAnotherEpisode() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(
            downloader: ChunkedEpisodeAudioDownloader(chunks: [Data("audio".utf8)]),
            fileStore: EpisodeDownloadFileStore(baseDirectory: directory)
        )
        let appModel = OpenCastAppModel(downloads: store, allowsAutomaticFeedRefresh: false)
        defer { appModel.playback.unload() }
        let current = try appModel.resolvedPlaybackEpisode(
            for: makeEpisode(episodeID: "current"), source: .stream, modelContext: context
        )
        try appModel.playback.load(current, startPosition: 27)
        let other = makeEpisode(episodeID: "other")
        store.startDownload(for: other, modelContext: context)
        try await store.waitForDownload(episodeID: other.episodeID)

        #expect(appModel.playback.currentEpisode?.id == current.id)
        #expect(appModel.playback.currentItemSourceIdentity?.assetURL == current.audioURL)
    }

    @Test("Downloaded playback marks missing files before throwing")
    func downloadedPlaybackMarksMissingFilesBeforeThrowing() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloadStore = DownloadStore(fileStore: fileStore)
        let appModel = OpenCastAppModel(
            library: LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory()),
            downloads: downloadStore
        )
        let episode = makeEpisode(episodeID: "missing-at-playback")
        let downloadRecord = try insertCompletedDownload(
            episodeID: episode.episodeID,
            podcastID: episode.podcastID,
            sourceAudioURL: URL(string: episode.audioURL!)!,
            fileStore: fileStore,
            context: context
        )
        try context.save()
        await downloadStore.load(modelContext: context)
        try fileStore.removeFile(relativePath: downloadRecord.localRelativePath)

        do {
            _ = try appModel.resolvedPlaybackEpisode(
                for: episode,
                source: .downloaded(downloadRecord),
                modelContext: context
            )
            Issue.record("Expected missing downloaded file to throw.")
        } catch EpisodeDownloadError.missingDownloadedFile {
        } catch {
            Issue.record("Expected missing downloaded file, got \(error).")
        }

        #expect(downloadRecord.state == .missing)
        #expect(downloadRecord.errorMessage == EpisodeDownloadError.missingDownloadedFile.localizedDescription)
        #expect(downloadStore.record(for: episode.episodeID)?.state == .missing)
    }

    @Test("Download setup errors are scoped to the failed episode")
    func downloadSetupErrorsAreScopedToFailedEpisode() throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let store = DownloadStore()
        let failedEpisode = makeEpisode(episodeID: "missing-audio", audioURL: nil)
        let unrelatedEpisode = makeEpisode(episodeID: "playable-audio")

        store.startDownload(for: failedEpisode, modelContext: context)

        let expectedMessage = EpisodeDownloadError.invalidAudioURL.localizedDescription
        #expect(store.lastErrorMessage == expectedMessage)
        #expect(store.lastErrorMessage(for: failedEpisode.episodeID) == expectedMessage)
        #expect(store.lastErrorMessage(for: unrelatedEpisode.episodeID) == nil)
    }

    @Test("Unsubscribe removes only downloads for that feed, after the delete is confirmed")
    func unsubscribeRemovesOnlyDownloadsForThatFeed() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloadStore = DownloadStore(fileStore: fileStore)
        let appModel = OpenCastAppModel(
            library: LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory()),
            downloads: downloadStore,
            allowsAutomaticFeedRefresh: false
        )
        let removedFeedURL = "https://example.com/removed.xml"
        let keptFeedURL = "https://example.com/kept.xml"
        let removedPath = try insertFeedAndDownload(
            feedURL: removedFeedURL,
            episodeID: "removed-episode",
            fileStore: fileStore,
            context: context
        )
        let keptPath = try insertFeedAndDownload(
            feedURL: keptFeedURL,
            episodeID: "kept-episode",
            fileStore: fileStore,
            context: context
        )
        try context.save()
        await appModel.library.load(modelContext: context)
        await downloadStore.load(modelContext: context)
        for feedURL in [removedFeedURL, keptFeedURL] {
            #expect(appModel.downloadSettings.setKeepLimitOverride(.two, forPodcastID: feedURL, modelContext: context))
            #expect(appModel.downloadSettings.setAutoDownloadsNewEpisodes(
                true,
                forPodcastID: feedURL,
                watermark: .distantPast,
                modelContext: context
            ))
        }

        let outcome = await appModel.unsubscribe(feedURL: removedFeedURL, modelContext: context)

        #expect(outcome == .removed(warning: nil))
        #expect(appModel.downloadSettings.autoDownloadPodcastIDs(in: [removedFeedURL, keptFeedURL]) == [keptFeedURL])
        #expect(appModel.downloadSettings.keepLimitOverride(forPodcastID: removedFeedURL) == nil)
        #expect(appModel.downloadSettings.keepLimitOverride(forPodcastID: keptFeedURL) == .two)
        let reloadedSettings = DownloadSettingsStore()
        reloadedSettings.load(modelContext: context)
        #expect(reloadedSettings.autoDownloadPodcastIDs(in: [removedFeedURL, keptFeedURL]) == [keptFeedURL])
        #expect(reloadedSettings.autoDownloadWatermark(forPodcastID: removedFeedURL) == nil)
        #expect(try context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).map(\.podcastID) == [keptFeedURL])
        #expect(fileStore.fileExists(relativePath: removedPath) == false)
        #expect(fileStore.fileExists(relativePath: keptPath))
        #expect(appModel.library.subscriptions.map(\.feedURL) == [keptFeedURL])
        #expect(appModel.library.episodes(forPodcastID: keptFeedURL).map(\.episodeID) == ["kept-episode"])
    }

    @Test("Clear Automatic Caches leaves explicit downloads intact")
    func clearAutomaticCachesLeavesExplicitDownloadsIntact() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let cacheController = OpenCastCacheController(
            rootDirectory: temporaryDirectory.appending(path: "Caches", directoryHint: .isDirectory)
        )
        let fileStore = EpisodeDownloadFileStore(
            baseDirectory: temporaryDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
        )
        let downloadStore = DownloadStore(fileStore: fileStore)
        let episode = makeEpisode(episodeID: "clear-cache-download")
        let downloadRecord = try insertCompletedDownload(
            episodeID: episode.episodeID,
            podcastID: episode.podcastID,
            sourceAudioURL: URL(string: episode.audioURL!)!,
            fileStore: fileStore,
            context: context
        )
        try context.save()
        await downloadStore.load(modelContext: context)
        try writeCacheFixture(in: cacheController.feedCacheDirectory, fileName: "feed.cache")
        try writeCacheFixture(in: cacheController.artworkCacheDirectory, fileName: "artwork.cache")

        cacheController.refreshSummaries()
        await cacheController.waitForPendingMaintenance()
        #expect(cacheController.feedCacheSummary.byteCount > 0)
        #expect(cacheController.artworkCacheSummary.byteCount > 0)

        cacheController.clearCaches()
        await cacheController.waitForPendingMaintenance()

        #expect(cacheController.feedCacheSummary.byteCount == 0)
        #expect(cacheController.artworkCacheSummary.byteCount == 0)
        let relativePath = try #require(downloadRecord.localRelativePath)
        #expect(downloadStore.record(for: episode.episodeID)?.episodeID == downloadRecord.episodeID)
        #expect(fileStore.fileExists(relativePath: relativePath))
        #expect(try context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).map(\.episodeID) == [episode.episodeID])
    }

    @Test("Delete All Downloads leaves automatic caches intact")
    func deleteAllDownloadsLeavesAutomaticCachesIntact() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let cacheController = OpenCastCacheController(
            rootDirectory: temporaryDirectory.appending(path: "Caches", directoryHint: .isDirectory)
        )
        let fileStore = EpisodeDownloadFileStore(
            baseDirectory: temporaryDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
        )
        let downloadStore = DownloadStore(fileStore: fileStore)
        let firstEpisode = makeEpisode(episodeID: "delete-all-downloads-first")
        let secondEpisode = makeEpisode(episodeID: "delete-all-downloads-second")
        let firstRecord = try insertCompletedDownload(
            episodeID: firstEpisode.episodeID,
            podcastID: firstEpisode.podcastID,
            sourceAudioURL: URL(string: firstEpisode.audioURL!)!,
            fileStore: fileStore,
            context: context
        )
        let secondRecord = try insertCompletedDownload(
            episodeID: secondEpisode.episodeID,
            podcastID: secondEpisode.podcastID,
            sourceAudioURL: URL(string: secondEpisode.audioURL!)!,
            fileStore: fileStore,
            context: context
        )
        let firstRelativePath = try #require(firstRecord.localRelativePath)
        let secondRelativePath = try #require(secondRecord.localRelativePath)
        try context.save()
        await downloadStore.load(modelContext: context)
        try writeCacheFixture(in: cacheController.feedCacheDirectory, fileName: "feed.cache")
        try writeCacheFixture(in: cacheController.artworkCacheDirectory, fileName: "artwork.cache")

        cacheController.refreshSummaries()
        await cacheController.waitForPendingMaintenance()
        #expect(cacheController.feedCacheSummary.byteCount > 0)
        #expect(cacheController.artworkCacheSummary.byteCount > 0)

        downloadStore.deleteAllDownloads(modelContext: context)
        cacheController.refreshSummaries()
        await cacheController.waitForPendingMaintenance()

        #expect(try context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).isEmpty)
        #expect(downloadStore.completedDownloadCount == 0)
        #expect(fileStore.fileExists(relativePath: firstRelativePath) == false)
        #expect(fileStore.fileExists(relativePath: secondRelativePath) == false)
        #expect(cacheController.feedCacheSummary.byteCount > 0)
        #expect(cacheController.artworkCacheSummary.byteCount > 0)
    }

    @Test("Batch deletion commits record deletions before any file removal")
    func batchDeletionCommitsRecordsBeforeFileRemoval() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let store = DownloadStore(fileStore: fileStore)
        let lockedDirectory = fileStore.downloadsDirectory.appending(
            path: "locked",
            directoryHint: .isDirectory
        )
        let failedFileURL = lockedDirectory.appending(path: "failed.mp3")
        let failedRelativePath = "\(EpisodeDownloadFileStore.directoryName)/locked/failed.mp3"

        try fileStore.prepareDownloadsDirectory()
        try FileManager.default.createDirectory(
            at: lockedDirectory,
            withIntermediateDirectories: true
        )
        try Data("undeletable".utf8).write(to: failedFileURL, options: .atomic)

        let failedRecord = EpisodeDownloadRecord(
            episodeID: "batch-delete-failure",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: "https://example.com/failure.mp3",
            localRelativePath: failedRelativePath,
            state: .completed,
            bytesReceived: 11,
            bytesExpected: 11
        )
        let succeededRecord = try insertCompletedDownload(
            episodeID: "batch-delete-success",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: URL(string: "https://example.com/success.mp3")!,
            fileStore: fileStore,
            context: context
        )
        let succeededRelativePath = try #require(succeededRecord.localRelativePath)
        context.insert(failedRecord)
        try context.save()
        await store.load(modelContext: context)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: lockedDirectory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: lockedDirectory.path
            )
        }

        let failedEpisodeID = failedRecord.episodeID
        let succeededEpisodeID = succeededRecord.episodeID
        store.deleteDownloads([failedRecord, succeededRecord], modelContext: context)

        #expect(try context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).isEmpty)
        #expect(store.record(for: failedEpisodeID) == nil)
        #expect(store.record(for: succeededEpisodeID) == nil)
        #expect(FileManager.default.fileExists(atPath: failedFileURL.path))
        #expect(fileStore.fileExists(relativePath: succeededRelativePath) == false)
        #expect(store.lastErrorMessage != nil)
    }

    @Test("Per-podcast storage cleanup removes completed downloads only")
    func perPodcastStorageCleanupKeepsActiveRecords() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let downloadStore = DownloadStore(fileStore: fileStore)
        let appModel = OpenCastAppModel(
            library: LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory()),
            downloads: downloadStore
        )
        let completedEpisode = makeEpisode(episodeID: "podcast-cleanup-completed")
        let pausedEpisode = makeEpisode(episodeID: "podcast-cleanup-paused")
        _ = try insertCompletedDownload(
            episodeID: completedEpisode.episodeID,
            podcastID: completedEpisode.podcastID,
            sourceAudioURL: URL(string: completedEpisode.audioURL!)!,
            fileStore: fileStore,
            context: context
        )
        try fileStore.prepareDownloadsDirectory()
        try Data("paused".utf8).write(
            to: fileStore.pausedPartialFileURL(episodeID: pausedEpisode.episodeID),
            options: .atomic
        )
        context.insert(EpisodeDownloadRecord(
            episodeID: pausedEpisode.episodeID,
            podcastID: pausedEpisode.podcastID,
            sourceAudioURL: pausedEpisode.audioURL!,
            state: .paused,
            bytesReceived: 6,
            bytesExpected: 100
        ))
        try context.save()
        await downloadStore.load(modelContext: context)

        try appModel.deleteCompletedDownloads(
            forPodcastID: completedEpisode.podcastID,
            modelContext: context
        )

        #expect(downloadStore.record(for: completedEpisode.episodeID) == nil)
        #expect(downloadStore.record(for: pausedEpisode.episodeID)?.state == .paused)
        #expect(FileManager.default.fileExists(
            atPath: fileStore.pausedPartialFileURL(episodeID: pausedEpisode.episodeID).path
        ))
    }

    @Test("Pausing preserves a stable partial and wakes download waiters")
    func pausingPreservesPartialAndWakesWaiters() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloader = ResumableGatedEpisodeAudioDownloader()
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "pause-download")

        try #require(store.startDownload(for: episode, modelContext: context))
        try #require(await waitUntil { store.byteProgress(for: episode.episodeID)?.bytesReceived == 3 })
        let waiter = Task {
            try await store.waitForDownload(episodeID: episode.episodeID)
        }

        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await waiter.value

        let record = try #require(store.record(for: episode.episodeID))
        #expect(record.state == .paused)
        #expect(record.bytesReceived == 3)
        #expect(record.errorMessage == nil)
        #expect(try Data(contentsOf: fileStore.pausedPartialFileURL(episodeID: episode.episodeID)) == Data("abc".utf8))
    }

    @Test("Pausing a real URLSession stream treats URL cancellation as a pause")
    func pausingURLSessionStreamPreservesPartial() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingDownloadTestURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let receivedByteCount = 64 * 1_024
        HangingDownloadTestURLProtocol.configure(
            body: Data(repeating: 0x5A, count: receivedByteCount),
            expectedByteCount: receivedByteCount * 2
        )
        let store = DownloadStore(
            downloader: URLSessionEpisodeAudioDownloader(session: session),
            fileStore: fileStore
        )
        let episode = makeEpisode(episodeID: "url-session-pause")

        store.startDownload(for: episode, modelContext: context)
        try #require(await waitUntil {
            store.byteProgress(for: episode.episodeID)?.bytesReceived == Int64(receivedByteCount)
        })

        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        #expect(store.record(for: episode.episodeID)?.state == .paused)
        #expect(store.record(for: episode.episodeID)?.bytesReceived == Int64(receivedByteCount))
        #expect(try fileStore.fileSize(
            at: fileStore.pausedPartialFileURL(episodeID: episode.episodeID)
        ) == Int64(receivedByteCount))
    }

    @Test("An immediate pause makes no request until the next download starts at zero", arguments: [false, true])
    func immediatePauseDoesNotTransfer(resume: Bool) async throws {
        let downloader = SequencedEpisodeAudioDownloader(steps: [.complete(Data("audio".utf8))])
        let fixture = try await KeepLimitFixture.make(downloader: downloader)
        let episode = fixture.episode("immediate-pause", podcastID: KeepLimitFixture.showA)
        let id = episode.episodeID
        try #require(fixture.downloads.startDownload(for: episode, modelContext: fixture.context))
        fixture.downloads.pauseDownload(episodeID: id, modelContext: fixture.context)
        try await fixture.downloads.waitForDownload(episodeID: id)
        #expect(downloader.requestCount == 0)
        try #require(fixture.downloads.record(for: id)?.state == .paused)
        try #require(fixture.appModel.downloadSettings.updatePauseShorteningDownloadMarks(
            [id: PauseShorteningDownloadMark(state: .made, podcastID: episode.podcastID)], modelContext: fixture.context
        ))

        if resume {
            fixture.downloads.resumeDownload(episodeID: id, modelContext: fixture.context)
        } else {
            try #require(fixture.downloads.startDownload(for: episode, modelContext: fixture.context))
        }
        try await fixture.downloads.waitForDownload(episodeID: id)

        #expect(downloader.requestOffsets == [0])
        #expect(fixture.downloads.record(for: id)?.state == .completed)
        #expect(fixture.appModel.downloadSettings.pauseShorteningDownloadMarks[id] == nil)
    }

    @Test("An immediate cancel succeeds even when the old temporary mark cannot be cleared")
    func immediateCancelDoesNotReportFailure() async throws {
        let settings = DownloadSettingsStore { _ in throw EpisodeDownloadError.interrupted }
        let downloader = RecordingHangingEpisodeAudioDownloader()
        let fixture = try await KeepLimitFixture.make(downloader: downloader, downloadSettings: settings)
        let episode = fixture.episode("immediate-cancel", podcastID: KeepLimitFixture.showA)
        let id = episode.episodeID
        try #require(fixture.downloads.startDownload(for: episode, modelContext: fixture.context))
        fixture.context.insert(LocalPreferenceRecord(
            key: "downloads.pauseShorteningDownload.\(id)", value: "made \(episode.podcastID)"
        ))
        try fixture.context.save()
        settings.load(modelContext: fixture.context)
        try #require(settings.pauseShorteningDownloadMarks[id]?.state == .made)

        try #require(settings.lastErrorMessage == nil)
        let cancelled = try #require(fixture.downloads.cancelDownload(episodeID: id, modelContext: fixture.context))
        await cancelled.value

        #expect(downloader.requestCount == 0)
        #expect(fixture.downloads.lastErrorMessage == nil)
        #expect(fixture.downloads.record(for: id) == nil)
        #expect(settings.lastErrorMessage != nil)
        #expect(settings.pauseShorteningDownloadMarks[id]?.state == .made)
    }

    @Test("A failed mark clear keeps a legacy download paused without requesting audio", arguments: [
        (false, Int64(0), nil as Data?),
        (true, Int64(3), Data("abc".utf8)),
    ])
    func failedMarkClearBlocksDownload(resume: Bool, bytes: Int64, partial: Data?) async throws {
        let downloader = SequencedEpisodeAudioDownloader(steps: [.complete(Data("audio".utf8))])
        let settings = DownloadSettingsStore { _ in throw EpisodeDownloadError.interrupted }
        let fixture = try await KeepLimitFixture.make(downloader: downloader, downloadSettings: settings)
        let episode = fixture.episode("legacy-paused", podcastID: KeepLimitFixture.showA)
        let id = episode.episodeID
        try fixture.fileStore.prepareDownloadsDirectory()
        let url = fixture.fileStore.pausedPartialFileURL(episodeID: id)
        try partial?.write(to: url)
        fixture.context.insert(EpisodeDownloadRecord(
            episodeID: id, podcastID: episode.podcastID, sourceAudioURL: try #require(episode.audioURL),
            state: .paused, bytesReceived: bytes, bytesExpected: 6, entityTag: "resume-etag"
        ))
        fixture.context.insert(LocalPreferenceRecord(
            key: "downloads.pauseShorteningDownload.\(id)", value: "made \(episode.podcastID)"
        ))
        try await fixture.reload()
        settings.load(modelContext: fixture.context)
        try #require(settings.pauseShorteningDownloadMarks[id]?.state == .made)
        try #require(fixture.downloads.record(for: id)?.state == .paused)

        if resume {
            fixture.downloads.resumeDownload(episodeID: id, modelContext: fixture.context)
        } else {
            #expect(!fixture.downloads.startDownload(for: episode, modelContext: fixture.context))
        }
        try await fixture.downloads.waitForDownload(episodeID: id)

        #expect(downloader.requestCount == 0)
        #expect(fixture.downloads.lastErrorMessage(for: id) != nil)
        #expect(settings.pauseShorteningDownloadMarks[id]?.state == .made)
        let record = try #require(fixture.downloads.record(for: id))
        #expect(record.state == .paused)
        #expect(record.bytesReceived == bytes)
        #expect(record.entityTag == "resume-etag")
        #expect((try? Data(contentsOf: url)) == partial)
    }

    @Test("Pausing before the first byte pauses at zero, survives reload, and resume starts over")
    func pausingBeforeTheFirstBytePausesAtZero() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloader = SilentThenCompletingEpisodeAudioDownloader()
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "pause-at-zero")

        store.startDownload(for: episode, modelContext: context)
        try #require(await waitUntil { downloader.resumeContexts().count == 1 })
        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let paused = try #require(store.record(for: episode.episodeID))
        #expect(paused.state == .paused)
        #expect(paused.bytesReceived == 0)
        #expect(paused.errorMessage == nil)
        #expect(store.lastErrorMessage == nil)
        #expect(!FileManager.default.fileExists(
            atPath: fileStore.pausedPartialFileURL(episodeID: episode.episodeID).path
        ))

        let relaunchedStore = DownloadStore(downloader: downloader, fileStore: fileStore)
        await relaunchedStore.load(modelContext: context)
        #expect(relaunchedStore.record(for: episode.episodeID)?.state == .paused)

        relaunchedStore.resumeDownload(episodeID: episode.episodeID, modelContext: context)
        try await relaunchedStore.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(relaunchedStore.record(for: episode.episodeID))
        let relativePath = try #require(record.localRelativePath)
        #expect(record.state == .completed)
        #expect(try Data(contentsOf: fileStore.fileURL(relativePath: relativePath)) == Data("abcdef".utf8))
        #expect(downloader.resumeContexts().allSatisfy { $0 == nil })
        #expect(downloader.resumeContexts().count == 2)
    }

    @Test("Pausing a real URLSession stream before its body arrives is a pause, not a failure")
    func pausingURLSessionStreamBeforeItsBodyPausesAtZero() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BodylessDownloadTestURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = DownloadStore(
            downloader: URLSessionEpisodeAudioDownloader(session: session),
            fileStore: fileStore
        )
        let episode = makeEpisode(episodeID: "url-session-pause-at-zero")

        // No wait before the pause: whether it lands before the response or
        // after it, no byte has arrived and the outcome has to be the same.
        store.startDownload(for: episode, modelContext: context)
        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(store.record(for: episode.episodeID))
        #expect(record.state == .paused)
        #expect(record.bytesReceived == 0)
        #expect(record.errorMessage == nil)
        #expect(!FileManager.default.fileExists(
            atPath: fileStore.pausedPartialFileURL(episodeID: episode.episodeID).path
        ))
    }

    @Test("Paused downloads survive reload and resume from the on-disk offset")
    func pausedDownloadsSurviveReloadAndResume() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloader = ResumableGatedEpisodeAudioDownloader()
        let firstStore = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "resume-download")

        firstStore.startDownload(for: episode, modelContext: context)
        #expect(await waitUntil { firstStore.byteProgress(for: episode.episodeID)?.bytesReceived == 3 })
        firstStore.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await firstStore.waitForDownload(episodeID: episode.episodeID)

        let relaunchedStore = DownloadStore(downloader: downloader, fileStore: fileStore)
        await relaunchedStore.load(modelContext: context)
        #expect(relaunchedStore.record(for: episode.episodeID)?.state == .paused)

        relaunchedStore.resumeDownload(episodeID: episode.episodeID, modelContext: context)
        relaunchedStore.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await relaunchedStore.waitForDownload(episodeID: episode.episodeID)
        let paused = try #require(relaunchedStore.record(for: episode.episodeID))
        try #require(paused.state == .paused)
        #expect(paused.bytesReceived == 3)
        #expect(paused.entityTag == "resume-etag")
        #expect(try Data(contentsOf: fileStore.pausedPartialFileURL(episodeID: episode.episodeID)) == Data("abc".utf8))
        #expect(downloader.resumeContexts().isEmpty)

        relaunchedStore.resumeDownload(episodeID: episode.episodeID, modelContext: context)
        try await relaunchedStore.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(relaunchedStore.record(for: episode.episodeID))
        let relativePath = try #require(record.localRelativePath)
        #expect(record.state == .completed)
        #expect(record.bytesReceived == 6)
        #expect(try Data(contentsOf: fileStore.fileURL(relativePath: relativePath)) == Data("abcdef".utf8))
        #expect(downloader.resumeContexts().last == EpisodeDownloadResumeContext(
            offset: 3,
            entityTag: "resume-etag",
            lastModified: "Wed, 01 Jul 2026 00:00:00 GMT"
        ))
    }

    @Test("A transient resume failure preserves newly received partial bytes")
    func transientResumeFailurePreservesPartial() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let downloader = ResumeFailingOnceEpisodeAudioDownloader()
        let store = DownloadStore(
            downloader: downloader,
            fileStore: fileStore
        )
        let episode = makeEpisode(episodeID: "resume-failure")

        store.startDownload(for: episode, modelContext: context)
        #expect(await waitUntil { store.byteProgress(for: episode.episodeID)?.bytesReceived == 3 })
        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        store.resumeDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let expectedError = URLError(.notConnectedToInternet).localizedDescription
        let record = try #require(store.record(for: episode.episodeID))
        #expect(record.state == .failed)
        #expect(record.bytesReceived == 4)
        #expect(record.errorMessage == expectedError)
        #expect(store.lastErrorMessage(for: episode.episodeID) == expectedError)
        #expect(store.activeDownloadCount == 0)
        #expect(store.failedOrMissingRecords.map(\.episodeID) == [episode.episodeID])
        #expect(try Data(
            contentsOf: fileStore.pausedPartialFileURL(episodeID: episode.episodeID)
        ) == Data("abcd".utf8))

        store.retryDownload(record, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let completedRecord = try #require(store.record(for: episode.episodeID))
        let relativePath = try #require(completedRecord.localRelativePath)
        #expect(completedRecord.state == .completed)
        #expect(try Data(contentsOf: fileStore.fileURL(relativePath: relativePath)) == Data("abcdef".utf8))
        #expect(downloader.resumeOffsets() == [3, 4])
    }

    @Test("Reconcile adopts interrupted partials and rejects missing paused files")
    func reconcileAdoptsInterruptedPartialAndRejectsMissingPausedFile() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        try fileStore.prepareDownloadsDirectory()
        try Data("partial audio".utf8).write(
            to: fileStore.temporaryFileURL(episodeID: "adopt-partial", token: "latest"),
            options: .atomic
        )
        try Data("stable partial".utf8).write(
            to: fileStore.pausedPartialFileURL(episodeID: "adopt-stable-partial"),
            options: .atomic
        )
        try Data("resume crash partial".utf8).write(
            to: fileStore.temporaryFileURL(episodeID: "paused-resume-crash", token: "resume-token"),
            options: .atomic
        )
        let completedBeforeStateSaveURL = URL(string: "https://example.com/completed-before-save.mp3")!
        let completedBeforeStateSavePath = fileStore.relativePath(
            episodeID: "completed-before-state-save",
            sourceAudioURL: completedBeforeStateSaveURL
        )
        try Data("completed audio".utf8).write(
            to: fileStore.fileURL(relativePath: completedBeforeStateSavePath),
            options: .atomic
        )
        context.insert(EpisodeDownloadRecord(
            episodeID: "adopt-partial",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: "https://example.com/adopt.mp3",
            state: .downloading,
            bytesReceived: 1,
            bytesExpected: 100
        ))
        context.insert(EpisodeDownloadRecord(
            episodeID: "adopt-stable-partial",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: "https://example.com/stable.mp3",
            state: .downloading,
            bytesReceived: 1,
            bytesExpected: 100
        ))
        context.insert(EpisodeDownloadRecord(
            episodeID: "completed-before-state-save",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: completedBeforeStateSaveURL.absoluteString,
            localRelativePath: completedBeforeStateSavePath,
            state: .downloading,
            bytesReceived: 1,
            bytesExpected: 100
        ))
        context.insert(EpisodeDownloadRecord(
            episodeID: "paused-resume-crash",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: "https://example.com/resume-crash.mp3",
            state: .paused,
            bytesReceived: 1,
            bytesExpected: 100
        ))
        context.insert(EpisodeDownloadRecord(
            episodeID: "missing-paused",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: "https://example.com/missing.mp3",
            state: .paused,
            bytesReceived: 12,
            bytesExpected: 100
        ))
        context.insert(EpisodeDownloadRecord(
            episodeID: "paused-at-zero",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: "https://example.com/paused-at-zero.mp3",
            state: .paused,
            bytesReceived: 0,
            bytesExpected: nil
        ))
        try context.save()

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        #expect(store.record(for: "adopt-partial")?.state == .paused)
        #expect(store.record(for: "adopt-partial")?.bytesReceived == 13)
        #expect(FileManager.default.fileExists(
            atPath: fileStore.pausedPartialFileURL(episodeID: "adopt-partial").path
        ))
        #expect(store.record(for: "adopt-stable-partial")?.state == .paused)
        #expect(store.record(for: "adopt-stable-partial")?.bytesReceived == 14)
        #expect(store.record(for: "completed-before-state-save")?.state == .completed)
        #expect(store.record(for: "completed-before-state-save")?.bytesReceived == 15)
        #expect(store.record(for: "completed-before-state-save")?.bytesExpected == 15)
        #expect(store.record(for: "paused-resume-crash")?.state == .paused)
        #expect(store.record(for: "paused-resume-crash")?.bytesReceived == 20)
        #expect(try Data(
            contentsOf: fileStore.pausedPartialFileURL(episodeID: "paused-resume-crash")
        ) == Data("resume crash partial".utf8))
        #expect(store.record(for: "missing-paused")?.state == .failed)
        #expect(store.record(for: "missing-paused")?.errorMessage == EpisodeDownloadError.interrupted.localizedDescription)
        #expect(store.record(for: "paused-at-zero")?.state == .paused)
        #expect(store.record(for: "paused-at-zero")?.errorMessage == nil)
    }

    @Test("Reconcile deletes files no download record claims")
    func reconcileDeletesUnclaimedFiles() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let claimedAudioURL = URL(string: "https://example.com/claimed-episode.mp3")!
        _ = try insertCompletedDownload(
            episodeID: "claimed-episode",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: claimedAudioURL,
            fileStore: fileStore,
            context: context
        )
        context.insert(EpisodeDownloadRecord(
            episodeID: "claimed-paused",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: "https://example.com/claimed-paused.mp3",
            state: .paused,
            bytesReceived: 14,
            bytesExpected: 100
        ))
        try Data("stable partial".utf8).write(
            to: fileStore.pausedPartialFileURL(episodeID: "claimed-paused"),
            options: .atomic
        )
        let orphanAudioURL = fileStore.fileURL(
            relativePath: "\(EpisodeDownloadFileStore.directoryName)/orphan-episode.mp3"
        )
        try Data("orphan audio".utf8).write(to: orphanAudioURL, options: .atomic)
        let orphanPartialURL = fileStore.temporaryFileURL(episodeID: "orphan-episode", token: "stranded")
        try Data("orphan partial".utf8).write(to: orphanPartialURL, options: .atomic)
        try context.save()

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let claimedPath = fileStore.relativePath(
            episodeID: "claimed-episode",
            sourceAudioURL: claimedAudioURL
        )
        #expect(store.lastErrorMessage == nil)
        #expect(fileStore.fileExists(relativePath: claimedPath))
        #expect(FileManager.default.fileExists(
            atPath: fileStore.pausedPartialFileURL(episodeID: "claimed-paused").path
        ))
        #expect(!FileManager.default.fileExists(atPath: orphanAudioURL.path))
        #expect(!FileManager.default.fileExists(atPath: orphanPartialURL.path))
    }

    @Test("Reconcile preserves a paused partial when its size cannot be read")
    func reconcilePreservesUnreadablePausedPartial() async throws {
        let fixture = try await KeepLimitFixture.make()
        let context = fixture.context
        let fileStore = fixture.fileStore
        let store = fixture.downloads
        let settings = fixture.appModel.downloadSettings
        try #require(settings.updatePauseShorteningDownloadMarks(
            ["orphan": PauseShorteningDownloadMark(state: .made, podcastID: KeepLimitFixture.showA)],
            modelContext: context
        ))
        let episodeID = "unreadable-paused-partial"
        let partialData = Data("preserve this partial".utf8)
        try fileStore.prepareDownloadsDirectory()
        let partialURL = fileStore.pausedPartialFileURL(episodeID: episodeID)
        try partialData.write(to: partialURL, options: .atomic)
        context.insert(EpisodeDownloadRecord(
            episodeID: episodeID,
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: "https://example.com/unreadable.mp3",
            state: .paused,
            bytesReceived: Int64(partialData.count),
            bytesExpected: 100
        ))
        try context.save()
        try #require(store.record(for: episodeID) == nil)

        let fileManager = FileManager.default
        let directoryPath = fileStore.downloadsDirectory.path
        let originalPermissions = try #require(
            fileManager.attributesOfItem(atPath: directoryPath)[.posixPermissions]
        )
        try fileManager.setAttributes([.posixPermissions: 0], ofItemAtPath: directoryPath)
        defer {
            try? fileManager.setAttributes(
                [.posixPermissions: originalPermissions],
                ofItemAtPath: directoryPath
            )
        }

        await store.load(modelContext: context)
        try #require(store.lastErrorMessage != nil)
        #expect(store.record(for: episodeID)?.state == .paused)
        #expect(store.record(for: episodeID)?.bytesReceived == Int64(partialData.count))
        #expect(store.activeDownloadCount == 1)

        try fileManager.setAttributes(
            [.posixPermissions: originalPermissions],
            ofItemAtPath: directoryPath
        )
        let storedRecords = try context.fetch(FetchDescriptor<EpisodeDownloadRecord>())
        #expect(storedRecords.contains { $0.episodeID == episodeID && $0.state == .paused })
        #expect(try Data(contentsOf: partialURL) == partialData)
        try #require(store.setAutoDeletesPlayedDownloads(!store.autoDeletesPlayedDownloads, modelContext: context))
        try #require(store.lastErrorMessage == nil)
        fixture.appModel.deleteDownloads(forPodcastID: KeepLimitFixture.showB, modelContext: context)
        #expect(settings.pauseShorteningDownloadMarks["orphan"]?.state == .made)

        await store.load(modelContext: context)
        try #require(store.lastErrorMessage == nil)
        fixture.appModel.deleteDownloads(forPodcastID: KeepLimitFixture.showB, modelContext: context)
        #expect(settings.pauseShorteningDownloadMarks["orphan"] == nil)
        #expect(store.record(for: episodeID)?.state == .paused)
        #expect(store.record(for: episodeID)?.bytesReceived == Int64(partialData.count))
    }

    @Test("Retry All restarts failed and missing records once and active count includes paused")
    func retryAllRestartsEligibleRecordsAndCountsActiveStates() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let store = DownloadStore(downloader: HangingEpisodeAudioDownloader(), fileStore: fileStore)
        for (episodeID, state) in [("failed-retry", EpisodeDownloadState.failed), ("missing-retry", .missing)] {
            context.insert(EpisodeDownloadRecord(
                episodeID: episodeID,
                podcastID: "https://example.com/feed.xml",
                sourceAudioURL: "https://example.com/\(episodeID).mp3",
                state: state,
                errorMessage: "Retry me"
            ))
        }
        try context.save()
        await store.load(modelContext: context)

        store.retryAllFailedDownloads(modelContext: context)
        #expect(await waitUntil {
            store.byteProgress(for: "failed-retry")?.bytesReceived == 7
                && store.byteProgress(for: "missing-retry")?.bytesReceived == 7
        })
        store.retryAllFailedDownloads(modelContext: context)

        #expect(store.failedOrMissingRecords.isEmpty)
        #expect(store.activeDownloadCount == 2)
        store.pauseDownload(episodeID: "failed-retry", modelContext: context)
        #expect(await waitUntil { store.record(for: "failed-retry")?.state == .paused })
        #expect(store.activeDownloadCount == 2)

        store.cancelDownload(episodeID: "failed-retry", modelContext: context)
        store.cancelDownload(episodeID: "missing-retry", modelContext: context)
    }

    @Test("Auto-delete preference persists and played downloads are swept only when enabled")
    func autoDeletePreferencePersistsAndControlsSweep() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloadStore = DownloadStore(fileStore: fileStore)
        let library = LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory())
        let appModel = OpenCastAppModel(library: library, downloads: downloadStore)
        let episode = makeEpisode(episodeID: "auto-delete-played")
        let record = try insertCompletedDownload(
            episodeID: episode.episodeID,
            podcastID: episode.podcastID,
            sourceAudioURL: URL(string: episode.audioURL!)!,
            fileStore: fileStore,
            context: context
        )
        let relativePath = try #require(record.localRelativePath)
        try context.save()
        await downloadStore.load(modelContext: context)
        #expect(library.markEpisodePlayed(episode, modelContext: context))

        appModel.sweepPlayedDownloadsIfEnabled(modelContext: context)
        #expect(downloadStore.record(for: episode.episodeID) != nil)

        #expect(downloadStore.setAutoDeletesPlayedDownloads(true, modelContext: context))
        appModel.sweepPlayedDownloadsIfEnabled(modelContext: context)
        #expect(downloadStore.record(for: episode.episodeID) == nil)
        #expect(fileStore.fileExists(relativePath: relativePath) == false)

        let relaunchedStore = DownloadStore(fileStore: fileStore)
        await relaunchedStore.load(modelContext: context)
        #expect(relaunchedStore.autoDeletesPlayedDownloads)
    }

    @Test("Auto-delete keeps the currently playing download")
    func autoDeleteSkipsCurrentlyPlayingDownload() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let downloadStore = DownloadStore(fileStore: fileStore)
        let library = LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory())
        let appModel = OpenCastAppModel(library: library, downloads: downloadStore)
        let episode = makeEpisode(episodeID: "auto-delete-playing")
        let record = try insertCompletedDownload(
            episodeID: episode.episodeID,
            podcastID: episode.podcastID,
            sourceAudioURL: URL(string: episode.audioURL!)!,
            fileStore: fileStore,
            context: context
        )
        try context.save()
        await downloadStore.load(modelContext: context)
        #expect(library.markEpisodePlayed(episode, modelContext: context))
        #expect(downloadStore.setAutoDeletesPlayedDownloads(true, modelContext: context))
        try appModel.playDownloadedEpisode(
            episode,
            downloadRecord: record,
            modelContext: context
        )

        appModel.sweepPlayedDownloadsIfEnabled(modelContext: context)

        #expect(downloadStore.record(for: episode.episodeID)?.state == .completed)
        appModel.playback.unload()
    }

    @Test("Auto-delete keeps downloads queued for an ad-free pass")
    func autoDeleteSkipsPassQueuedDownload() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let downloadStore = DownloadStore(
            downloader: HangingEpisodeAudioDownloader(),
            fileStore: fileStore
        )
        let library = LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory())
        // The real BGTaskScheduler traps on a second same-identifier
        // registration in one host process.
        let appModel = OpenCastAppModel(
            library: library,
            downloads: downloadStore,
            adFreePassBackgroundSession: EpisodeAdFreePassBackgroundSession(
                scheduler: FakeAdFreePassContinuedTaskScheduler()
            )
        )
        let queuedEpisode = makeEpisode(episodeID: "auto-delete-pass-queued")
        let blocker = makeEpisode(episodeID: "auto-delete-pass-blocker")
        _ = try insertCompletedDownload(
            episodeID: queuedEpisode.episodeID,
            podcastID: queuedEpisode.podcastID,
            sourceAudioURL: URL(string: queuedEpisode.audioURL!)!,
            fileStore: fileStore,
            context: context
        )
        try context.save()
        await downloadStore.load(modelContext: context)
        #expect(library.markEpisodePlayed(queuedEpisode, modelContext: context))
        #expect(downloadStore.setAutoDeletesPlayedDownloads(true, modelContext: context))

        appModel.startAdFreePass(for: blocker, modelContext: context)
        #expect(await waitUntil { appModel.adFreePass.activeEpisodeID == blocker.episodeID })
        appModel.startAdFreePass(for: queuedEpisode, modelContext: context)
        #expect(await waitUntil {
            if case .queued = appModel.adFreePass.queueStatus(for: queuedEpisode.episodeID) {
                return true
            }
            return false
        })

        appModel.sweepPlayedDownloadsIfEnabled(modelContext: context)

        #expect(downloadStore.record(for: queuedEpisode.episodeID)?.state == .completed)
        appModel.adFreePass.reset()
        downloadStore.cancelDownload(episodeID: blocker.episodeID, modelContext: context)
    }

    @Test("Auto-delete keeps downloads used by an active transcription")
    func autoDeleteSkipsActivelyTranscribingDownload() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let downloadStore = DownloadStore(fileStore: fileStore)
        let transcriptions = EpisodeTranscriptionStore(
            transcriber: HangingAutoDeleteEpisodeTranscriber(),
            fileStore: EpisodeTranscriptFileStore(baseDirectory: temporaryDirectory)
        )
        let library = LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory())
        let appModel = OpenCastAppModel(
            library: library,
            downloads: downloadStore,
            transcriptions: transcriptions
        )
        let episode = makeEpisode(episodeID: "auto-delete-transcribing")
        let record = try insertCompletedDownload(
            episodeID: episode.episodeID,
            podcastID: episode.podcastID,
            sourceAudioURL: URL(string: episode.audioURL!)!,
            fileStore: fileStore,
            context: context
        )
        try context.save()
        await downloadStore.load(modelContext: context)
        #expect(library.markEpisodePlayed(episode, modelContext: context))
        #expect(downloadStore.setAutoDeletesPlayedDownloads(true, modelContext: context))
        let localFileURL = try #require(downloadStore.localFileURL(for: record))
        transcriptions.startTranscription(
            episode,
            downloadRecord: record,
            localFileURL: localFileURL,
            engine: .appleSpeech,
            modelIdentity: EpisodeTranscriptionModelIdentity(
                modelIdentifier: "apple-speech-transcriber.en_US",
                version: "iOS 26 test",
                treeSHA256: "installed-en-US"
            ),
            languageCode: "en-US",
            modelContext: context
        )
        #expect(await waitUntil {
            transcriptions.isActivelyTranscribing(episodeID: episode.episodeID)
        })

        appModel.sweepPlayedDownloadsIfEnabled(modelContext: context)

        #expect(downloadStore.record(for: episode.episodeID)?.state == .completed)
        transcriptions.cancelTranscription(episodeID: episode.episodeID, modelContext: context)
    }

    @Test("Auto-delete sweeps a played download whose completed transcript matches it")
    func autoDeleteSweepsPlayedTranscriptMatchedDownload() async throws {
        let transcriptFileStore = EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
        let transcriptions = EpisodeTranscriptionStore(fileStore: transcriptFileStore)
        let fixture = try await KeepLimitFixture.make(transcriptions: transcriptions)
        let episode = fixture.episode("scanned-swept", podcastID: KeepLimitFixture.showA)
        let record = try fixture.insert(episode.episodeID, podcastID: episode.podcastID, completedDay: 1)
        let downloadHash = record.sourceFileSHA256
        let downloadPath = try #require(record.localRelativePath)
        let transcriptPath = try writeCompletedTranscript(
            for: record,
            fileStore: transcriptFileStore,
            context: fixture.context
        )
        try await fixture.reload()
        transcriptions.load(modelContext: fixture.context)
        #expect(fixture.library.markEpisodePlayed(episode, modelContext: fixture.context))
        #expect(fixture.downloads.setAutoDeletesPlayedDownloads(true, modelContext: fixture.context))
        #expect(!downloadHash.isEmpty)
        #expect(transcriptions.record(for: episode.episodeID)?.sourceFileSHA256 == downloadHash)
        try #require(transcriptions.record(for: episode.episodeID)?.state == .completed)

        fixture.appModel.sweepPlayedDownloadsIfEnabled(modelContext: fixture.context)

        #expect(fixture.downloads.record(for: episode.episodeID) == nil)
        #expect(!fixture.fileStore.fileExists(relativePath: downloadPath))
        let transcript = try #require(transcriptions.record(for: episode.episodeID))
        #expect(transcript.state == .completed)
        #expect(transcript.sourceFileSHA256 == downloadHash)
        #expect(transcriptFileStore.documentExists(relativePath: transcriptPath))
    }

    @Test("A completed matching transcript with an open remote reference keeps the download")
    func autoDeleteKeepsTranscriptMatchedDownloadWithRemoteReference() async throws {
        let transcriptFileStore = EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
        let transcriptions = EpisodeTranscriptionStore(fileStore: transcriptFileStore)
        let jobs = RemoteTranscriptionJobStore(
            defaults: try #require(UserDefaults(suiteName: "SweepRemoteReference-\(UUID().uuidString)"))
        )
        let fixture = try await KeepLimitFixture.make(
            transcriptions: transcriptions,
            remoteTranscriptionJobStore: jobs
        )
        let episode = fixture.episode("scanned-remote", podcastID: KeepLimitFixture.showA)
        let record = try fixture.insert(episode.episodeID, podcastID: episode.podcastID, completedDay: 1)
        try writeCompletedTranscript(for: record, fileStore: transcriptFileStore, context: fixture.context)
        try await fixture.reload()
        transcriptions.load(modelContext: fixture.context)
        #expect(fixture.library.markEpisodePlayed(episode, modelContext: fixture.context))
        #expect(fixture.downloads.setAutoDeletesPlayedDownloads(true, modelContext: fixture.context))
        // A remote run imports its transcript before it clears its reference.
        _ = jobs.reference(for: episode.episodeID)
        try #require(transcriptions.record(for: episode.episodeID)?.state == .completed)

        fixture.appModel.sweepPlayedDownloadsIfEnabled(modelContext: fixture.context)

        #expect(fixture.downloads.record(for: episode.episodeID)?.state == .completed)

        jobs.clearReference(for: episode.episodeID)
        fixture.appModel.sweepPlayedDownloadsIfEnabled(modelContext: fixture.context)

        #expect(fixture.downloads.record(for: episode.episodeID) == nil)
    }

    @Test("The removable count matches what Remove Played removes")
    func removablePlayedDownloadCountMatchesRemovePlayed() async throws {
        let transcriptFileStore = EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
        let transcriptions = EpisodeTranscriptionStore(fileStore: transcriptFileStore)
        let fixture = try await KeepLimitFixture.make(transcriptions: transcriptions)
        let scanned = try fixture.insert("count-a-1", podcastID: KeepLimitFixture.showA, completedDay: 1)
        let current = try fixture.insert("count-a-2", podcastID: KeepLimitFixture.showA, completedDay: 2)
        let played = try fixture.insert("count-b-1", podcastID: KeepLimitFixture.showB, completedDay: 1)
        try fixture.insert("count-b-2", podcastID: KeepLimitFixture.showB, completedDay: 2)
        for record in [scanned, current] {
            try writeCompletedTranscript(for: record, fileStore: transcriptFileStore, context: fixture.context)
        }
        try await fixture.reload()
        transcriptions.load(modelContext: fixture.context)
        for record in [scanned, current, played] {
            #expect(fixture.library.markEpisodePlayed(
                fixture.episode(record.episodeID, podcastID: record.podcastID),
                modelContext: fixture.context
            ))
        }
        try fixture.appModel.playDownloadedEpisode(
            fixture.episode("count-a-2", podcastID: KeepLimitFixture.showA),
            downloadRecord: current,
            modelContext: fixture.context
        )
        defer { fixture.appModel.playback.unload() }
        #expect(fixture.library.progressRecord(for: "count-a-2")?.isPlayed == true)
        #expect(fixture.appModel.playback.currentEpisode?.id.rawValue == "count-a-2")
        try #require(transcriptions.record(for: "count-a-1")?.state == .completed)
        try #require(transcriptions.record(for: "count-a-2")?.state == .completed)
        #expect(fixture.appModel.removablePlayedDownloadCount() == 2)

        fixture.appModel.deletePlayedDownloads(modelContext: fixture.context)

        #expect(fixture.appModel.removablePlayedDownloadCount() == 0)
        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["count-a-2"])
        #expect(fixture.episodeIDs(for: KeepLimitFixture.showB) == ["count-b-2"])
    }

    @Test("The removable count invalidates when protection changes")
    func removablePlayedDownloadCountInvalidatesWhenProtectionChanges() async throws {
        let transcriptions = EpisodeTranscriptionStore(
            transcriber: HangingAutoDeleteEpisodeTranscriber(),
            fileStore: EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
        )
        let jobs = RemoteTranscriptionJobStore(
            defaults: try #require(UserDefaults(suiteName: "RemovableCount-\(UUID().uuidString)"))
        )
        let fixture = try await KeepLimitFixture.make(
            transcriptions: transcriptions,
            remoteTranscriptionJobStore: jobs
        )
        let appModel = fixture.appModel
        let episode = fixture.episode("count-protected", podcastID: KeepLimitFixture.showA)
        let record = try fixture.insert(episode.episodeID, podcastID: episode.podcastID, completedDay: 1)
        try await fixture.reload()
        #expect(fixture.library.markEpisodePlayed(episode, modelContext: fixture.context))
        #expect(appModel.removablePlayedDownloadCount() == 1)

        let localReservation = try transcriptions.reserveLocalWork(for: episode.episodeID).get()
        #expect(transcriptions.holdsWorkReservation(forEpisodeID: episode.episodeID))
        await confirmation("releasing a local reservation invalidates the count") { invalidated in
            withObservationTracking {
                #expect(appModel.removablePlayedDownloadCount() == 0)
            } onChange: {
                invalidated()
            }
            transcriptions.releaseLocalWork(localReservation)
        }
        #expect(appModel.removablePlayedDownloadCount() == 1)

        let remoteReservation = try transcriptions.reserveRemoteWork(for: episode.episodeID).get()
        #expect(transcriptions.holdsWorkReservation(forEpisodeID: episode.episodeID))
        await confirmation("releasing a remote reservation invalidates the count") { invalidated in
            withObservationTracking {
                #expect(appModel.removablePlayedDownloadCount() == 0)
            } onChange: {
                invalidated()
            }
            transcriptions.releaseRemoteWork(remoteReservation)
        }
        #expect(appModel.removablePlayedDownloadCount() == 1)

        _ = jobs.reference(for: episode.episodeID)
        await confirmation("clearing a remote job reference invalidates the count") { invalidated in
            withObservationTracking {
                #expect(appModel.removablePlayedDownloadCount() == 0)
            } onChange: {
                invalidated()
            }
            jobs.clearReference(for: episode.episodeID)
        }
        #expect(appModel.removablePlayedDownloadCount() == 1)

        let localFileURL = try #require(fixture.downloads.localFileURL(for: record))
        await confirmation("starting a transcription invalidates the count") { invalidated in
            withObservationTracking {
                #expect(appModel.removablePlayedDownloadCount() == 1)
            } onChange: {
                invalidated()
            }
            #expect(transcriptions.startTranscription(
                episode,
                downloadRecord: record,
                localFileURL: localFileURL,
                engine: .appleSpeech,
                modelIdentity: EpisodeTranscriptionModelIdentity(
                    modelIdentifier: "apple-speech-transcriber.en_US",
                    version: "iOS 26 test",
                    treeSHA256: "installed-en-US"
                ),
                languageCode: "en-US",
                modelContext: fixture.context
            ))
        }
        #expect(appModel.removablePlayedDownloadCount() == 0)

        await confirmation("cancelling the transcription invalidates the count") { invalidated in
            withObservationTracking {
                #expect(appModel.removablePlayedDownloadCount() == 0)
            } onChange: {
                invalidated()
            }
            transcriptions.cancelTranscription(episodeID: episode.episodeID, modelContext: fixture.context)
            #expect(await waitUntil { !transcriptions.isActivelyTranscribing(episodeID: episode.episodeID) })
        }
        #expect(appModel.removablePlayedDownloadCount() == 1)
    }

    @Test("Keep Downloaded keeps a show's most recently completed downloads, by completion time")
    func keepLimitTrimsByCompletionTime() async throws {
        let fixture = try await KeepLimitFixture.make()
        // createdAt runs the other way, so only completedAt can order these.
        let showA = try (1...4).map { day in
            try fixture.insert("trim-a-\(day)", podcastID: KeepLimitFixture.showA, completedDay: day, createdDay: 10 - day)
        }
        for day in 1...2 {
            try fixture.insert("trim-b-\(day)", podcastID: KeepLimitFixture.showB, completedDay: day)
        }
        try await fixture.reload()
        let deletedPaths = try showA.prefix(2).map { try #require($0.localRelativePath) }

        #expect(fixture.appModel.setKeepLimitOverride(.two, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["trim-a-3", "trim-a-4"])
        #expect(fixture.episodeIDs(for: KeepLimitFixture.showB) == ["trim-b-1", "trim-b-2"])
        #expect(deletedPaths.allSatisfy { !fixture.fileStore.fileExists(relativePath: $0) })
        #expect(try fixture.context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).count == 4)
    }

    @Test("Downloads completed before completedAt existed rank by when they were first requested")
    func keepLimitFallsBackToCreatedAt() async throws {
        let fixture = try await KeepLimitFixture.make()
        for day in [1, 3, 5] {
            try fixture.insert("legacy-\(day)", podcastID: KeepLimitFixture.showA, completedDay: nil, createdDay: day)
        }
        try fixture.insert("modern-4", podcastID: KeepLimitFixture.showA, completedDay: 4)
        try await fixture.reload()

        #expect(fixture.appModel.setDefaultKeepLimit(.two, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["legacy-5", "modern-4"])
    }

    @Test("A Clever Speed download goes once its episode is played; the listener's own stays")
    func playedPauseShorteningDownloadIsDeleted() async throws {
        let fixture = try await KeepLimitFixture.make()
        for episodeID in ["stream-played", "stream-unplayed", "saved-played"] {
            try fixture.insert(episodeID, podcastID: KeepLimitFixture.showA, completedDay: 1).createdAt = .now
        }
        try await fixture.reload()
        let mark = PauseShorteningDownloadMark(state: .made, podcastID: KeepLimitFixture.showA)
        #expect(fixture.appModel.downloadSettings.updatePauseShorteningDownloadMarks(
            ["stream-played": mark, "stream-unplayed": mark],
            modelContext: fixture.context
        ))

        for episodeID in ["stream-played", "saved-played"] {
            #expect(fixture.appModel.markEpisodePlayed(
                fixture.episode(episodeID, podcastID: KeepLimitFixture.showA),
                modelContext: fixture.context
            ))
        }

        #expect(!fixture.downloads.autoDeletesPlayedDownloads)
        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["saved-played", "stream-unplayed"])
        #expect(fixture.appModel.downloadSettings.pauseShorteningDownloadMarks == ["stream-unplayed": mark])
    }

    @Test(
        "An unfinished Clever Speed download goes once its episode is played, and the listener's own stays",
        arguments: [EpisodeDownloadState.downloading, .paused, .failed]
    )
    func playedUnfinishedPauseShorteningDownloadIsDeleted(state: EpisodeDownloadState) async throws {
        let fixture = try await KeepLimitFixture.make(
            downloader: state == .failed
                ? ScriptedEpisodeAudioDownloader(contents: nil)
                : HangingEpisodeAudioDownloader()
        )
        await fixture.downloads.load(modelContext: fixture.context)
        let episodes = ["stream", "saved"].map { fixture.episode($0, podcastID: KeepLimitFixture.showA) }
        for episode in episodes {
            #expect(fixture.downloads.startDownload(for: episode, modelContext: fixture.context))
        }
        if state == .paused {
            #expect(await waitUntil { fixture.downloads.byteProgress(for: "stream")?.bytesReceived == 7 })
            #expect(await waitUntil { fixture.downloads.byteProgress(for: "saved")?.bytesReceived == 7 })
            fixture.downloads.pauseDownload(episodeID: "stream", modelContext: fixture.context)
            fixture.downloads.pauseDownload(episodeID: "saved", modelContext: fixture.context)
        }
        #expect(await waitUntil { fixture.downloads.records.allSatisfy { $0.state == state } })
        #expect(fixture.appModel.downloadSettings.updatePauseShorteningDownloadMarks(
            ["stream": PauseShorteningDownloadMark(state: .made, podcastID: KeepLimitFixture.showA)],
            modelContext: fixture.context
        ))

        for episode in episodes {
            #expect(fixture.appModel.markEpisodePlayed(episode, modelContext: fixture.context))
        }

        #expect(fixture.downloads.records.map(\.episodeID) == ["saved"])
        #expect(!FileManager.default.fileExists(atPath: fixture.fileStore.pausedPartialFileURL(episodeID: "stream").path))
        #expect(fixture.appModel.downloadSettings.pauseShorteningDownloadMarks.isEmpty)
        fixture.downloads.cancelDownload(episodeID: "saved", modelContext: fixture.context)
    }

    enum AgedDownload {
        case cleverSpeedCopy, currentEpisode, transcriptAudio, cancelledTranscriptionAudio, listenersOwn
    }

    @Test(
        "A Clever Speed copy goes after a week without a listen, or once five others are more recent",
        arguments: [
            (AgedDownload.cleverSpeedCopy, [8.0], [String]()),
            (.cleverSpeedCopy, [6], ["aged-0"]),
            (.cleverSpeedCopy, [1, 3, 6, 2, 5, 4], ["aged-0", "aged-1", "aged-3", "aged-4", "aged-5"]),
            (.currentEpisode, [8], ["aged-0"]),
            (.transcriptAudio, [8], ["aged-0"]),
            (.cancelledTranscriptionAudio, [8], []),
            (.listenersOwn, [8, 1], ["aged-0", "aged-1"]),
        ]
    )
    func abandonedPauseShorteningDownloadIsDeleted(
        first: AgedDownload,
        listenedDaysAgo: [Double],
        remaining: [String]
    ) async throws {
        let transcriptFileStore = EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
        let transcriptions = EpisodeTranscriptionStore(fileStore: transcriptFileStore)
        let fixture = try await KeepLimitFixture.make(transcriptions: transcriptions)
        let show = KeepLimitFixture.showA
        let records = try listenedDaysAgo.indices.map {
            try fixture.insert("aged-\($0)", podcastID: show, completedDay: 0)
        }
        if first == .transcriptAudio {
            try writeCompletedTranscript(for: records[0], fileStore: transcriptFileStore, context: fixture.context)
        }
        if first == .cancelledTranscriptionAudio {
            fixture.context.insert(EpisodeTranscriptRecord(
                episodeID: "aged-0",
                podcastID: show,
                sourceAudioURL: records[0].sourceAudioURL,
                sourceFileSHA256: records[0].sourceFileSHA256,
                state: .cancelled
            ))
        }
        try await fixture.reload()
        transcriptions.load(modelContext: fixture.context)
        let copies = first == .listenersOwn ? records.dropFirst() : records[...]
        let mark = PauseShorteningDownloadMark(state: .made, podcastID: show)
        #expect(fixture.appModel.downloadSettings.updatePauseShorteningDownloadMarks(
            Dictionary(uniqueKeysWithValues: copies.map { ($0.episodeID, mark) }),
            modelContext: fixture.context
        ))
        if first == .currentEpisode {
            try fixture.appModel.playDownloadedEpisode(
                fixture.episode("aged-0", podcastID: show),
                downloadRecord: records[0],
                modelContext: fixture.context
            )
        }
        defer { fixture.appModel.playback.unload() }
        for (record, days) in zip(records, listenedDaysAgo) {
            fixture.context.insert(EpisodeProgressRecord(
                episodeID: record.episodeID,
                podcastID: show,
                position: 60,
                duration: 3_600,
                updatedAt: .now.addingTimeInterval(-days * 86_400)
            ))
        }
        fixture.library.refreshProgressRecords(modelContext: fixture.context)

        fixture.appModel.sweepPlayedDownloadsIfEnabled(modelContext: fixture.context)

        #expect(!fixture.downloads.autoDeletesPlayedDownloads)
        #expect(fixture.episodeIDs(for: show) == remaining)
        #expect(fixture.appModel.downloadSettings.pauseShorteningDownloadMarks.keys.allSatisfy(remaining.contains))
    }

    @Test("A legacy partial stays idle on launch and becomes a regular download on Retry", arguments: [
        (EpisodeDownloadState.failed, EpisodeDownloadState.failed),
        (.downloading, .paused),
        (.paused, .paused),
    ])
    func retryLegacyCleverSpeedPartial(stored: EpisodeDownloadState, restored: EpisodeDownloadState) async throws {
        let downloader = ResumableGatedEpisodeAudioDownloader()
        let fixture = try await KeepLimitFixture.make(downloader: downloader)
        let episode = fixture.episode("legacy-failure", podcastID: KeepLimitFixture.showA)
        let id = episode.episodeID
        try fixture.fileStore.prepareDownloadsDirectory()
        let partial = fixture.fileStore.pausedPartialFileURL(episodeID: id)
        try Data("abc".utf8).write(to: partial)
        fixture.context.insert(EpisodeDownloadRecord(
            episodeID: id, podcastID: episode.podcastID, sourceAudioURL: try #require(episode.audioURL),
            state: stored, bytesReceived: 3, bytesExpected: 6, entityTag: "resume-etag"
        ))
        fixture.context.insert(LocalPreferenceRecord(
            key: "downloads.pauseShorteningDownload.\(id)", value: "made \(episode.podcastID)"
        ))
        try fixture.context.save()

        await fixture.appModel.ensureCoreStoresLoaded(modelContext: fixture.context)
        let record = try #require(fixture.downloads.record(for: id))
        try #require(record.state == restored)
        #expect(downloader.requestCount == 0)
        try #require(fixture.appModel.downloadSettings.pauseShorteningDownloadMarks[id]?.state == .made)
        #expect(try Data(contentsOf: partial) == Data("abc".utf8))
        fixture.downloads.retryDownload(record, modelContext: fixture.context)
        try #require(await waitUntil { record.state == .completed })

        #expect(downloader.resumeContexts().map(\.offset) == [3])
        #expect(fixture.appModel.markEpisodePlayed(episode, modelContext: fixture.context))
        #expect(fixture.downloads.record(for: id)?.state == .completed)
        let reloaded = DownloadSettingsStore()
        reloaded.load(modelContext: fixture.context)
        #expect(reloaded.pauseShorteningDownloadMarks[id] == nil)
    }

    @Test("Launch keeps legacy Clever Speed marks only for surviving temporary downloads")
    func launchDropsOrphanedPauseShorteningMark() async throws {
        let fixture = try await KeepLimitFixture.make()
        try fixture.insert("stream", podcastID: KeepLimitFixture.showA, completedDay: 1)
        for (episodeID, value) in [
            ("stream", "made https://example.com/feed.xml"),
            ("orphan", "made https://example.com/feed.xml"),
            ("turned-down", "cancelled https://example.com/feed.xml"),
        ] {
            try LocalPreferenceRecord.upsert(
                key: "downloads.pauseShorteningDownload.\(episodeID)",
                value: value,
                modelContext: fixture.context
            )
        }
        try fixture.context.save()

        fixture.appModel.downloadSettings.load(modelContext: fixture.context)
        fixture.appModel.deleteDownloads(forPodcastID: KeepLimitFixture.showB, modelContext: fixture.context)
        #expect(fixture.appModel.downloadSettings.pauseShorteningDownloadMarks["stream"]?.state == .made)

        await fixture.appModel.ensureCoreStoresLoaded(modelContext: fixture.context)

        let relaunched = DownloadSettingsStore()
        relaunched.load(modelContext: fixture.context)
        #expect(relaunched.pauseShorteningDownloadMarks == [
            "stream": PauseShorteningDownloadMark(state: .made, podcastID: KeepLimitFixture.showA),
        ])
    }

    @Test("The trim neither counts a Clever Speed download nor removes one")
    func keepLimitIgnoresPauseShorteningDownloads() async throws {
        let fixture = try await KeepLimitFixture.make()
        for (day, episodeID) in ["stream-old", "saved-old", "saved-new", "stream-new"].enumerated() {
            try fixture.insert(episodeID, podcastID: KeepLimitFixture.showA, completedDay: day)
        }
        try await fixture.reload()
        let mark = PauseShorteningDownloadMark(state: .made, podcastID: KeepLimitFixture.showA)
        #expect(fixture.appModel.downloadSettings.updatePauseShorteningDownloadMarks(
            ["stream-old": mark, "stream-new": mark],
            modelContext: fixture.context
        ))

        #expect(fixture.appModel.setKeepLimitOverride(.one, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["saved-new", "stream-new", "stream-old"])
    }

    @Test("The playing download is never trimmed and keeps its place above the limit")
    func keepLimitKeepsPlayingDownload() async throws {
        let fixture = try await KeepLimitFixture.make()
        let oldest = try fixture.insert("playing-1", podcastID: KeepLimitFixture.showA, completedDay: 1)
        for day in 2...3 {
            try fixture.insert("playing-\(day)", podcastID: KeepLimitFixture.showA, completedDay: day)
        }
        try await fixture.reload()
        try fixture.appModel.playDownloadedEpisode(
            fixture.episode("playing-1", podcastID: KeepLimitFixture.showA),
            downloadRecord: oldest,
            modelContext: fixture.context
        )
        defer { fixture.appModel.playback.unload() }

        #expect(fixture.appModel.setKeepLimitOverride(.one, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["playing-1", "playing-3"])
    }

    @Test("The trim keeps a download that is being transcribed")
    func keepLimitKeepsTranscribingDownload() async throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        let transcriptions = EpisodeTranscriptionStore(
            transcriber: HangingAutoDeleteEpisodeTranscriber(),
            fileStore: EpisodeTranscriptFileStore(baseDirectory: temporaryDirectory)
        )
        let fixture = try await KeepLimitFixture.make(transcriptions: transcriptions)
        let oldest = try fixture.insert("transcribing-1", podcastID: KeepLimitFixture.showA, completedDay: 1)
        try fixture.insert("transcribing-2", podcastID: KeepLimitFixture.showA, completedDay: 2)
        try await fixture.reload()
        let localFileURL = try #require(fixture.downloads.localFileURL(for: oldest))
        transcriptions.startTranscription(
            fixture.episode("transcribing-1", podcastID: KeepLimitFixture.showA),
            downloadRecord: oldest,
            localFileURL: localFileURL,
            engine: .appleSpeech,
            modelIdentity: EpisodeTranscriptionModelIdentity(
                modelIdentifier: "apple-speech-transcriber.en_US",
                version: "iOS 26 test",
                treeSHA256: "installed-en-US"
            ),
            languageCode: "en-US",
            modelContext: fixture.context
        )
        #expect(await waitUntil { transcriptions.isActivelyTranscribing(episodeID: "transcribing-1") })

        #expect(fixture.appModel.setKeepLimitOverride(.one, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["transcribing-1", "transcribing-2"])
        transcriptions.cancelTranscription(episodeID: "transcribing-1", modelContext: fixture.context)
    }

    @Test("The trim keeps a download queued for an ad-free pass")
    func keepLimitKeepsPassQueuedDownload() async throws {
        let fixture = try await KeepLimitFixture.make(downloader: HangingEpisodeAudioDownloader())
        try fixture.insert("pass-queued-1", podcastID: KeepLimitFixture.showA, completedDay: 1)
        try fixture.insert("pass-queued-2", podcastID: KeepLimitFixture.showA, completedDay: 2)
        try await fixture.reload()
        let blocker = makeEpisode(episodeID: "pass-queued-blocker")
        let queued = fixture.episode("pass-queued-1", podcastID: KeepLimitFixture.showA)
        fixture.appModel.startAdFreePass(for: blocker, modelContext: fixture.context)
        #expect(await waitUntil { fixture.appModel.adFreePass.activeEpisodeID == blocker.episodeID })
        fixture.appModel.startAdFreePass(for: queued, modelContext: fixture.context)
        #expect(await waitUntil {
            if case .queued = fixture.appModel.adFreePass.queueStatus(for: queued.episodeID) {
                return true
            }
            return false
        })

        #expect(fixture.appModel.setKeepLimitOverride(.one, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["pass-queued-1", "pass-queued-2"])
        fixture.appModel.adFreePass.reset()
        fixture.downloads.cancelDownload(episodeID: blocker.episodeID, modelContext: fixture.context)
    }

    @Test("A failed launch protects a pending pass and its audio through recovery")
    func failedLaunchPreservesQueuedDownload() async throws {
        let fixture = try await KeepLimitFixture.make(downloader: HangingEpisodeAudioDownloader())
        let context = fixture.context
        let show = KeepLimitFixture.showA
        context.insert(SubscriptionRecord(feedURL: show, title: "Show"))
        try fixture.insert("pending", podcastID: show, completedDay: 1)
        try fixture.insert("newer", podcastID: show, completedDay: 2)
        context.insert(AdFreePassQueueItemRecord(
            episodeID: "pending", podcastID: show, originRawValue: AdFreePassQueueOrigin.manual.rawValue, sequence: 0
        ))
        try context.save()
        let model = OpenCastAppModel(
            localLibraryCacheStore: LoadFailingCacheStore(recoveringWith: LocalLibraryCacheSnapshot(
                podcastsByFeedURL: [:], episodes: [fixture.episode("pending", podcastID: show)], refreshLogs: []
            )),
            downloads: fixture.downloads,
            analysisKeys: AnalysisProviderKeyStore(storage: InMemoryAnalysisProviderKeyStorage())
        )
        defer { model.adFreePass.reset() }
        await model.ensurePlaybackSurfaceHydrated(modelContext: context)
        #expect(model.setKeepLimitOverride(.one, forPodcastID: show, modelContext: context))
        let pending = FetchDescriptor<AdFreePassQueueItemRecord>()
        #expect(try ModelContext(context.container).fetch(pending).map(\.episodeID) == ["pending"])
        #expect(fixture.episodeIDs(for: show) == ["newer", "pending"])

        try await model.library.reloadPersistedData(modelContext: context)
        model.trimDownloadsToKeepLimits(modelContext: context)
        #expect(model.adFreePass.queueStatus(for: "pending") != .notQueued)
        #expect(try ModelContext(context.container).fetch(pending).map(\.episodeID) == ["pending"])
        #expect(fixture.episodeIDs(for: show) == ["newer", "pending"])
    }

    @Test("The trim keeps a download a transcription request holds before transcribing starts")
    func keepLimitKeepsReservedDownload() async throws {
        let transcriptions = EpisodeTranscriptionStore()
        let fixture = try await KeepLimitFixture.make(transcriptions: transcriptions)
        try fixture.insert("reserved-local-1", podcastID: KeepLimitFixture.showA, completedDay: 1)
        try fixture.insert("reserved-remote-2", podcastID: KeepLimitFixture.showA, completedDay: 2)
        try fixture.insert("reserved-newest-3", podcastID: KeepLimitFixture.showA, completedDay: 3)
        try await fixture.reload()
        let local = try transcriptions.workCoordinator.reserveLocal(episodeID: "reserved-local-1").get()
        let remote = try transcriptions.workCoordinator.reserveRemote(
            episodeID: "reserved-remote-2",
            activeLocalEpisodeID: nil
        ).get()
        #expect(!transcriptions.isActivelyTranscribing(episodeID: "reserved-local-1"))

        #expect(fixture.appModel.setKeepLimitOverride(.one, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["reserved-local-1", "reserved-newest-3", "reserved-remote-2"])

        transcriptions.workCoordinator.releaseLocal(local)
        transcriptions.workCoordinator.releaseRemote(remote)
        fixture.appModel.trimDownloadsToKeepLimits(modelContext: fixture.context)
        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["reserved-newest-3"])
    }

    @Test("The trim keeps a download whose remote transcription job may still ask for an exact copy")
    func keepLimitKeepsRemoteJobDownload() async throws {
        let defaults = try #require(UserDefaults(suiteName: "KeepLimitRemoteJob-\(UUID().uuidString)"))
        let jobs = RemoteTranscriptionJobStore(defaults: defaults)
        let fixture = try await KeepLimitFixture.make(remoteTranscriptionJobStore: jobs)
        try fixture.insert("remote-job-1", podcastID: KeepLimitFixture.showA, completedDay: 1)
        try fixture.insert("remote-job-2", podcastID: KeepLimitFixture.showA, completedDay: 2)
        try await fixture.reload()
        _ = jobs.reference(for: "remote-job-1")

        #expect(fixture.appModel.setKeepLimitOverride(.one, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["remote-job-1", "remote-job-2"])
    }

    @Test("The trim removes a played download whose completed transcript matches it")
    func keepLimitRemovesPlayedTranscriptMatchedDownload() async throws {
        let transcriptFileStore = EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
        let transcriptions = EpisodeTranscriptionStore(fileStore: transcriptFileStore)
        let fixture = try await KeepLimitFixture.make(transcriptions: transcriptions)
        let matched = try fixture.insert("matched-1", podcastID: KeepLimitFixture.showA, completedDay: 1)
        try fixture.insert("matched-2", podcastID: KeepLimitFixture.showA, completedDay: 2)
        try writeCompletedTranscript(for: matched, fileStore: transcriptFileStore, context: fixture.context)
        try await fixture.reload()
        transcriptions.load(modelContext: fixture.context)
        #expect(fixture.library.markEpisodePlayed(
            fixture.episode("matched-1", podcastID: KeepLimitFixture.showA),
            modelContext: fixture.context
        ))
        #expect(!matched.sourceFileSHA256.isEmpty)
        #expect(transcriptions.record(for: "matched-1")?.sourceFileSHA256 == matched.sourceFileSHA256)
        try #require(transcriptions.record(for: "matched-1")?.state == .completed)

        #expect(fixture.appModel.setKeepLimitOverride(.one, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["matched-2"])
        #expect(transcriptions.record(for: "matched-1")?.state == .completed)
    }

    @Test(
        "Only an enrolled show can lose unheard scanned audio to Keep Downloaded",
        arguments: [
            (true, true, ["hard-newest-3", "hard-playing-2"]),
            (false, true, ["hard-newest-3", "hard-playing-2", "hard-scanned-1"]),
            (nil, true, ["hard-newest-3", "hard-playing-2"]),
            (nil, false, ["hard-newest-3", "hard-playing-2", "hard-scanned-1"]),
        ]
    )
    func keepLimitIsHardForDetectAdsShows(override: Bool?, subscribed: Bool, expected: [String]) async throws {
        let transcriptFileStore = EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
        let transcriptions = EpisodeTranscriptionStore(fileStore: transcriptFileStore)
        let fixture = try await KeepLimitFixture.make(transcriptions: transcriptions)
        let show = KeepLimitFixture.showA
        if subscribed {
            fixture.context.insert(SubscriptionRecord(feedURL: show, title: "Scanned"))
            try fixture.context.save()
            await fixture.library.load(modelContext: fixture.context)
        }
        let scanned = try fixture.insert("hard-scanned-1", podcastID: show, completedDay: 1)
        let playing = try fixture.insert("hard-playing-2", podcastID: show, completedDay: 2)
        try fixture.insert("hard-newest-3", podcastID: show, completedDay: 3)
        for record in [scanned, playing] {
            try writeCompletedTranscript(for: record, fileStore: transcriptFileStore, context: fixture.context)
        }
        try await fixture.reload()
        transcriptions.load(modelContext: fixture.context)
        try #require(transcriptions.record(for: "hard-scanned-1")?.state == .completed)
        try #require(transcriptions.record(for: "hard-playing-2")?.state == .completed)
        #expect(fixture.library.progressRecord(for: "hard-scanned-1")?.isPlayed != true)
        let settings = fixture.appModel.downloadSettings
        try #require(settings.setDefaultKeepLimit(.three, modelContext: fixture.context))
        try #require(settings.setDefaultDetectAds(since: .now, modelContext: fixture.context))
        if let override {
            try #require(settings.setAutoDownloadsNewEpisodes(true, forPodcastID: show, watermark: .distantPast, modelContext: fixture.context))
            try #require(settings.setDetectsAdsInNewEpisodes(override, forPodcastID: show, modelContext: fixture.context))
        }
        try fixture.appModel.playDownloadedEpisode(
            fixture.episode("hard-playing-2", podcastID: show),
            downloadRecord: playing,
            modelContext: fixture.context
        )
        defer { fixture.appModel.playback.unload() }

        #expect(fixture.appModel.setKeepLimitOverride(.one, forPodcastID: show, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: show) == expected)
    }

    @Test("Only the trim keeps a transcript's audio, and only an unplayed episode's exact hash match")
    func transcriptAudioNeedsAnExactHashMatchAndOnlyTheTrimKeepsIt() async throws {
        func makeFixture() async throws -> KeepLimitFixture {
            let transcriptFileStore = EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
            let transcriptions = EpisodeTranscriptionStore(fileStore: transcriptFileStore)
            let fixture = try await KeepLimitFixture.make(transcriptions: transcriptions)
            try fixture.insert("boundary-no-transcript", podcastID: KeepLimitFixture.showA, completedDay: 1)
            let unhashed = try fixture.insert("boundary-unhashed", podcastID: KeepLimitFixture.showA, completedDay: 2)
            try writeCompletedTranscript(for: unhashed, fileStore: transcriptFileStore, context: fixture.context)
            unhashed.sourceFileSHA256 = ""
            let unequal = try fixture.insert("boundary-unequal", podcastID: KeepLimitFixture.showA, completedDay: 3)
            try writeCompletedTranscript(
                for: unequal,
                sourceFileSHA256: OpenCastSHA256.hash(Data("other bytes".utf8)),
                fileStore: transcriptFileStore,
                context: fixture.context
            )
            let matched = try fixture.insert("boundary-matched", podcastID: KeepLimitFixture.showA, completedDay: 4)
            try writeCompletedTranscript(for: matched, fileStore: transcriptFileStore, context: fixture.context)
            try fixture.insert("boundary-newest", podcastID: KeepLimitFixture.showA, completedDay: 5)
            try await fixture.reload()
            transcriptions.load(modelContext: fixture.context)
            for episodeID in ["boundary-unhashed", "boundary-unequal", "boundary-matched"] {
                #expect(transcriptions.record(for: episodeID)?.state == .completed)
                #expect(transcriptions.record(for: episodeID)?.sourceFileSHA256.isEmpty == false)
            }
            #expect(fixture.downloads.record(for: "boundary-no-transcript")?.sourceFileSHA256.isEmpty == false)
            #expect(fixture.downloads.record(for: "boundary-unhashed")?.sourceFileSHA256 == "")
            #expect(transcriptions.record(for: "boundary-unequal")?.sourceFileSHA256
                != fixture.downloads.record(for: "boundary-unequal")?.sourceFileSHA256)
            #expect(transcriptions.record(for: "boundary-matched")?.sourceFileSHA256
                == fixture.downloads.record(for: "boundary-matched")?.sourceFileSHA256)
            return fixture
        }

        let sweepFixture = try await makeFixture()
        for episodeID in ["boundary-no-transcript", "boundary-unhashed", "boundary-unequal"] {
            #expect(sweepFixture.library.markEpisodePlayed(
                sweepFixture.episode(episodeID, podcastID: KeepLimitFixture.showA),
                modelContext: sweepFixture.context
            ))
        }
        #expect(sweepFixture.downloads.setAutoDeletesPlayedDownloads(true, modelContext: sweepFixture.context))

        sweepFixture.appModel.sweepPlayedDownloadsIfEnabled(modelContext: sweepFixture.context)

        #expect(sweepFixture.episodeIDs(for: KeepLimitFixture.showA) == ["boundary-matched", "boundary-newest"])

        let trimFixture = try await makeFixture()

        #expect(trimFixture.appModel.setKeepLimitOverride(.one, forPodcastID: KeepLimitFixture.showA, modelContext: trimFixture.context))

        #expect(trimFixture.episodeIDs(for: KeepLimitFixture.showA) == ["boundary-matched", "boundary-newest"])
    }

    @Test("The launch sweep and trim remove a played scanned download above its show's limit once")
    func launchSweepThenTrimRemovesPlayedTranscriptMatchedDownloadOnce() async throws {
        let transcriptFileStore = EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
        let transcriptions = EpisodeTranscriptionStore(fileStore: transcriptFileStore)
        let fixture = try await KeepLimitFixture.make(transcriptions: transcriptions)
        let scanned = try fixture.insert("launch-a-1", podcastID: KeepLimitFixture.showA, completedDay: 1)
        try fixture.insert("launch-a-2", podcastID: KeepLimitFixture.showA, completedDay: 2)
        let otherShowScanned = try fixture.insert("launch-b-1", podcastID: KeepLimitFixture.showB, completedDay: 1)
        try fixture.insert("launch-b-2", podcastID: KeepLimitFixture.showB, completedDay: 2)
        for record in [scanned, otherShowScanned] {
            try writeCompletedTranscript(for: record, fileStore: transcriptFileStore, context: fixture.context)
        }
        let scannedPath = try #require(scanned.localRelativePath)
        try await fixture.reload()
        transcriptions.load(modelContext: fixture.context)
        // Saved without the app model, so nothing has trimmed show A yet.
        #expect(fixture.appModel.downloadSettings.setKeepLimitOverride(
            .one,
            forPodcastID: KeepLimitFixture.showA,
            modelContext: fixture.context
        ))
        #expect(fixture.library.markEpisodePlayed(
            fixture.episode("launch-a-1", podcastID: KeepLimitFixture.showA),
            modelContext: fixture.context
        ))
        #expect(fixture.downloads.setAutoDeletesPlayedDownloads(true, modelContext: fixture.context))
        try #require(transcriptions.record(for: "launch-a-1")?.state == .completed)
        try #require(transcriptions.record(for: "launch-b-1")?.state == .completed)

        fixture.appModel.sweepPlayedDownloadsIfEnabled(modelContext: fixture.context)

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["launch-a-2"])

        fixture.appModel.trimDownloadsToKeepLimits(modelContext: fixture.context)

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["launch-a-2"])
        #expect(fixture.episodeIDs(for: KeepLimitFixture.showB) == ["launch-b-1", "launch-b-2"])
        #expect(try fixture.context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).count == 3)
        #expect(!fixture.fileStore.fileExists(relativePath: scannedPath))
        #expect(transcriptions.record(for: "launch-a-1")?.state == .completed)
    }

    @Test("Played state doesn't decide what the trim keeps")
    func keepLimitIgnoresPlayedState() async throws {
        let fixture = try await KeepLimitFixture.make()
        try fixture.insert("played-1", podcastID: KeepLimitFixture.showA, completedDay: 1)
        try fixture.insert("played-2", podcastID: KeepLimitFixture.showA, completedDay: 2)
        try await fixture.reload()
        #expect(fixture.library.markEpisodePlayed(
            fixture.episode("played-2", podcastID: KeepLimitFixture.showA),
            modelContext: fixture.context
        ))

        #expect(fixture.appModel.setKeepLimitOverride(.one, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["played-2"])
    }

    @Test("No Limit never trims, at launch or on activation")
    func noLimitNeverTrims() async throws {
        let fixture = try await KeepLimitFixture.make()
        for day in 1...12 {
            try fixture.insert("unlimited-\(day)", podcastID: KeepLimitFixture.showA, completedDay: day)
        }
        try await fixture.reload()

        fixture.appModel.trimDownloadsToKeepLimits(modelContext: fixture.context)

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA).count == 12)
    }

    @Test("Changing the default trims every show without its own limit; a show's own limit wins")
    func defaultLimitTrimsAllShowsAndOverrideWins() async throws {
        let fixture = try await KeepLimitFixture.make()
        for day in 1...4 {
            try fixture.insert("default-a-\(day)", podcastID: KeepLimitFixture.showA, completedDay: day)
            try fixture.insert("default-b-\(day)", podcastID: KeepLimitFixture.showB, completedDay: day)
        }
        try await fixture.reload()
        #expect(fixture.appModel.downloadSettings.setKeepLimitOverride(
            .three,
            forPodcastID: KeepLimitFixture.showA,
            modelContext: fixture.context
        ))

        #expect(fixture.appModel.setDefaultKeepLimit(.one, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["default-a-2", "default-a-3", "default-a-4"])
        #expect(fixture.episodeIDs(for: KeepLimitFixture.showB) == ["default-b-4"])
    }

    @Test("Changing a show's limit trims only that show")
    func showLimitTrimsOnlyThatShow() async throws {
        let fixture = try await KeepLimitFixture.make()
        for day in 1...3 {
            try fixture.insert("scoped-a-\(day)", podcastID: KeepLimitFixture.showA, completedDay: day)
            try fixture.insert("scoped-b-\(day)", podcastID: KeepLimitFixture.showB, completedDay: day)
        }
        try await fixture.reload()
        // Saved without the app model, so nothing has trimmed show B yet.
        #expect(fixture.appModel.downloadSettings.setDefaultKeepLimit(.one, modelContext: fixture.context))

        #expect(fixture.appModel.setKeepLimitOverride(.two, forPodcastID: KeepLimitFixture.showA, modelContext: fixture.context))

        #expect(fixture.episodeIDs(for: KeepLimitFixture.showA) == ["scoped-a-2", "scoped-a-3"])
        #expect(fixture.episodeIDs(for: KeepLimitFixture.showB).count == 3)
    }

    @Test("A finished download trims its show, outside the completion commit, and keeps itself")
    func completionTrimsShow() async throws {
        let fixture = try await KeepLimitFixture.make(
            downloader: ChunkedEpisodeAudioDownloader(chunks: [Data("fresh".utf8)])
        )
        let episode = makeEpisode(episodeID: "completion-new")
        try fixture.insert("completion-old", podcastID: episode.podcastID, completedDay: 1)
        try await fixture.reload()
        #expect(fixture.appModel.downloadSettings.setKeepLimitOverride(
            .one,
            forPodcastID: episode.podcastID,
            modelContext: fixture.context
        ))

        fixture.downloads.startDownload(for: episode, modelContext: fixture.context)
        try await fixture.downloads.waitForDownload(episodeID: episode.episodeID)

        #expect(fixture.downloads.record(for: episode.episodeID)?.state == .completed)
        #expect(fixture.downloads.record(for: episode.episodeID)?.completedAt != nil)
        #expect(await waitUntil { fixture.downloads.record(for: "completion-old") == nil })
        #expect(fixture.episodeIDs(for: episode.podcastID) == ["completion-new"])
    }

    @Test("onDownloadCompleted fires once per finished download, never for reloads or deletes")
    func completionHookFiresOnce() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let store = DownloadStore(
            downloader: ChunkedEpisodeAudioDownloader(chunks: [Data("abc".utf8), Data("def".utf8)]),
            fileStore: fileStore
        )
        var completedEpisodeIDs: [String] = []
        store.onDownloadCompleted = { record, _ in
            completedEpisodeIDs.append(record.episodeID)
        }
        let episode = makeEpisode(episodeID: "hook-once")

        store.startDownload(for: episode, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)
        await store.load(modelContext: context)
        let record = try #require(store.record(for: episode.episodeID))
        store.deleteDownload(record, modelContext: context)

        #expect(completedEpisodeIDs == [episode.episodeID])
    }

    @Test("Completed download persists the assembled-file hash and exposes source identity")
    func completedDownloadPersistsSourceIdentity() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let downloader = ChunkedEpisodeAudioDownloader(chunks: [Data("abc".utf8), Data("def".utf8)])
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "identity-fresh")

        store.startDownload(for: episode, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(store.record(for: episode.episodeID))
        #expect(record.sourceFileSHA256 == OpenCastSHA256.hash(Data("abcdef".utf8)))

        let identity = try #require(store.completedSourceIdentity(for: episode.episodeID))
        #expect(identity.sha256 == OpenCastSHA256.hash(Data("abcdef".utf8)))
        #expect(identity.byteCount == 6)
        #expect(identity.durationSeconds == nil)
    }

    @Test("Source identity invalidates when the local file drifts or disappears")
    func sourceIdentityInvalidatesOnFileDrift() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let downloader = ChunkedEpisodeAudioDownloader(chunks: [Data("abcdef".utf8)])
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "identity-drift")

        store.startDownload(for: episode, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)
        #expect(store.completedSourceIdentity(for: episode.episodeID) != nil)

        let record = try #require(store.record(for: episode.episodeID))
        let fileURL = try #require(store.localFileURL(for: record))
        try Data("replaced-with-longer-bytes".utf8).write(to: fileURL, options: .atomic)
        #expect(store.completedSourceIdentity(for: episode.episodeID) == nil)

        try FileManager.default.removeItem(at: fileURL)
        #expect(store.completedSourceIdentity(for: episode.episodeID) == nil)
    }

    @Test("Launch reconciliation drops the hash of a completed download whose size drifted and keeps an unchanged one")
    func reconcileDropsHashWhenCompletedSizeDrifts() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let drifted = try insertCompletedDownload(
            episodeID: "size-drifted",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: "https://example.com/size-drifted.mp3")),
            data: Data("abcdef".utf8),
            fileStore: fileStore,
            context: context
        )
        let unchanged = try insertCompletedDownload(
            episodeID: "size-unchanged",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: "https://example.com/size-unchanged.mp3")),
            data: Data("abcdef".utf8),
            fileStore: fileStore,
            context: context
        )
        try context.save()
        try Data("abcdefgh".utf8).write(
            to: fileStore.fileURL(relativePath: try #require(drifted.localRelativePath)),
            options: .atomic
        )

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let driftedRecord = try #require(store.record(for: "size-drifted"))
        #expect(driftedRecord.state == .completed)
        #expect(driftedRecord.bytesReceived == 8)
        #expect(driftedRecord.sourceFileSHA256.isEmpty)
        #expect(store.completedSourceIdentity(for: "size-drifted") == nil)
        let unchangedRecord = try #require(store.record(for: "size-unchanged"))
        #expect(unchangedRecord.sourceFileSHA256 == OpenCastSHA256.hash(Data("abcdef".utf8)))
        #expect(store.completedSourceIdentity(for: "size-unchanged")?.sha256 == unchanged.sourceFileSHA256)
    }

    @Test("Launch reconciliation's extension repair drops the hash when it corrects the size")
    func reconcileExtensionRepairDropsHashOnSizeDrift() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let audio = EpisodeDownloadAudioFixtures.taggedMP3
        let inserted = try insertCompletedDownload(
            episodeID: "repair-drifted",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: Self.extensionlessAudioURL)),
            data: audio,
            fileStore: fileStore,
            context: context
        )
        let storedPath = try #require(inserted.localRelativePath)
        try #require(storedPath.hasSuffix(".audio"))
        try context.save()
        // Still sniffs as MP3, so the repair renames it, at its new size.
        let driftedAudio = audio + Data("trailing bytes".utf8)
        try driftedAudio.write(to: fileStore.fileURL(relativePath: storedPath), options: .atomic)

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let record = try #require(store.record(for: "repair-drifted"))
        let repairedPath = try #require(record.localRelativePath)
        #expect(store.lastErrorMessage == nil)
        #expect(record.state == .completed)
        #expect(repairedPath.hasSuffix(".mp3"))
        #expect(record.bytesReceived == Int64(driftedAudio.count))
        #expect(record.sourceFileSHA256.isEmpty)
        #expect(store.completedSourceIdentity(for: "repair-drifted") == nil)
    }

    @Test("Launch reconciliation drops the hash of a completed download whose file is gone")
    func reconcileDropsHashWhenMarkingMissing() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let inserted = try insertCompletedDownload(
            episodeID: "hashed-missing",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: "https://example.com/hashed-missing.mp3")),
            fileStore: fileStore,
            context: context
        )
        try #require(!inserted.sourceFileSHA256.isEmpty)
        try context.save()
        try FileManager.default.removeItem(
            at: fileStore.fileURL(relativePath: try #require(inserted.localRelativePath))
        )

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let record = try #require(store.record(for: "hashed-missing"))
        #expect(record.state == .missing)
        #expect(record.sourceFileSHA256.isEmpty)
    }

    @Test("Adopting a hash trusts a completed download a pause left unhashed at full size")
    func adoptSourceHashTrustsUnhashedCompletedDownload() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let audio = Data("complete".utf8)
        let store = DownloadStore(
            downloader: CompletedBytesHangingEpisodeAudioDownloader(data: audio),
            fileStore: fileStore
        )
        let episode = makeEpisode(episodeID: "adopt-paused-complete")
        store.startDownload(for: episode, modelContext: context)
        #expect(await waitUntil {
            store.record(for: episode.episodeID)?.state == .downloading
                && store.byteProgress(for: episode.episodeID)?.bytesReceived == Int64(audio.count)
        })
        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)
        let record = try #require(store.record(for: episode.episodeID))
        try #require(record.state == .completed)
        try #require(record.sourceFileSHA256.isEmpty)
        #expect(store.completedSourceIdentity(for: episode.episodeID) == nil)

        let sha256 = OpenCastSHA256.hash(audio)
        let measuredFile = try #require(store.completedFileStamp(of: record))
        #expect(try store.adoptSourceHash(
            sha256,
            byteCount: Int64(audio.count),
            measuredFile: measuredFile,
            for: episode.episodeID,
            modelContext: context
        ))

        #expect(record.sourceFileSHA256 == sha256)
        #expect(store.completedSourceIdentity(for: episode.episodeID)?.sha256 == sha256)
        let stored = try #require(try context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).first)
        #expect(stored.sourceFileSHA256 == sha256)
    }

    @Test("Adopting a hash refuses a hashed, a non-completed and a differently sized download, and a file stamped before a replacement")
    func adoptSourceHashRefusesRecordsItCannotVouchFor() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let data = Data("downloaded bytes".utf8)
        let hashed = try insertCompletedDownload(
            episodeID: "adopt-hashed",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: "https://example.com/adopt-hashed.mp3")),
            data: data,
            fileStore: fileStore,
            context: context
        )
        let unhashed = try insertCompletedDownload(
            episodeID: "adopt-unhashed",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: "https://example.com/adopt-unhashed.mp3")),
            data: data,
            fileStore: fileStore,
            context: context
        )
        unhashed.sourceFileSHA256 = ""
        context.insert(
            EpisodeDownloadRecord(
                episodeID: "adopt-missing",
                podcastID: "https://example.com/feed.xml",
                sourceAudioURL: "https://example.com/adopt-missing.mp3",
                state: .missing,
                bytesReceived: Int64(data.count),
                bytesExpected: Int64(data.count)
            )
        )
        try context.save()
        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)
        let adopted = OpenCastSHA256.hash(Data("other bytes".utf8))
        let byteCount = Int64(data.count)
        let hashedRecord = try #require(store.record(for: "adopt-hashed"))
        let unhashedRecord = try #require(store.record(for: "adopt-unhashed"))
        let hashedFile = try #require(store.completedFileStamp(of: hashedRecord))
        let unhashedFile = try #require(store.completedFileStamp(of: unhashedRecord))

        #expect(try !store.adoptSourceHash(adopted, byteCount: byteCount, measuredFile: hashedFile, for: "adopt-hashed", modelContext: context))
        #expect(store.record(for: "adopt-hashed")?.sourceFileSHA256 == hashed.sourceFileSHA256)

        #expect(try !store.adoptSourceHash(adopted, byteCount: byteCount, measuredFile: unhashedFile, for: "adopt-missing", modelContext: context))
        #expect(store.record(for: "adopt-missing")?.sourceFileSHA256.isEmpty == true)

        #expect(try !store.adoptSourceHash(adopted, byteCount: byteCount + 1, measuredFile: unhashedFile, for: "adopt-unhashed", modelContext: context))
        #expect(store.record(for: "adopt-unhashed")?.sourceFileSHA256.isEmpty == true)
        #expect(store.completedSourceIdentity(for: "adopt-unhashed") == nil)

        // Measured before a replacement completed the download again.
        let earlierFile = EpisodeDownloadFileStamp(
            localRelativePath: unhashedFile.localRelativePath,
            completedAt: (unhashedFile.completedAt ?? .now).addingTimeInterval(-60),
            byteCount: unhashedFile.byteCount,
            modificationDate: unhashedFile.modificationDate
        )
        #expect(try !store.adoptSourceHash(adopted, byteCount: byteCount, measuredFile: earlierFile, for: "adopt-unhashed", modelContext: context))
        #expect(store.record(for: "adopt-unhashed")?.sourceFileSHA256.isEmpty == true)

        // The same unhashed record with its real byte count and its current
        // file is adoptable, so each refusal above is its own argument's doing.
        #expect(try store.adoptSourceHash(adopted, byteCount: byteCount, measuredFile: unhashedFile, for: "adopt-unhashed", modelContext: context))
    }

    @Test("A download replaced by other bytes of its size while its hash is computed is never trusted with that hash")
    func downloadReplacedWhileHashedIsNotTrustedWithTheEarlierHash() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let first = Data("the first assembly".utf8)
        let replacement = Data("THE FIRST ASSEMBLY".utf8)
        let third = Data("a third assembly, downloaded in full".utf8)
        let downloader = SequencedEpisodeAudioDownloader(steps: [
            .holdAtFullSize(first),
            .holdAtFullSize(replacement),
            .complete(third),
        ])
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "adopt-replaced-while-hashed")
        try await completeUnhashedByPausingAtFullSize(episode, byteCount: first.count, store: store, context: context)

        var didReplace = false
        let trusted = try await TrustedCompletedDownload.ensure(
            for: episode,
            downloads: store,
            modelContext: context,
            onWaitStarted: {},
            measure: { fileURL in
                let measured = try await EpisodeTranscriptionSourceIdentity.load(from: fileURL)
                if !didReplace {
                    didReplace = true
                    // The hash of the first bytes is in hand; before it is
                    // adopted the download is replaced by other bytes of the
                    // same size, again left unhashed by a pause.
                    try await completeUnhashedByPausingAtFullSize(
                        episode,
                        byteCount: replacement.count,
                        store: store,
                        context: context
                    )
                }
                return measured
            }
        )

        let trustedBytes = try Data(contentsOf: trusted.fileURL)
        #expect(trusted.identity.sha256 == OpenCastSHA256.hash(trustedBytes))
        #expect(store.record(for: episode.episodeID)?.sourceFileSHA256 != OpenCastSHA256.hash(first))
        // The refused adoption downloads once more, and the full download is
        // hashed as it completes.
        #expect(downloader.requestCount == 3)
        #expect(trustedBytes == third)
        #expect(store.completedSourceIdentity(for: episode.episodeID)?.sha256 == OpenCastSHA256.hash(third))
    }

    @Test(
        "A hashing failure over a download of its recorded size is thrown without a re-download; a file gone while it was hashed downloads once more",
        arguments: DownloadHashFailure.allCases
    )
    func hashingFailureDownloadsAgainOnlyForAGoneFile(failure: DownloadHashFailure) async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let unhashed = Data("an unhashed assembly".utf8)
        let redownloaded = Data("a full re-download of the episode".utf8)
        let downloader = SequencedEpisodeAudioDownloader(steps: [
            .holdAtFullSize(unhashed),
            .complete(redownloaded),
        ])
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "hash-failure-\(failure)")
        try await completeUnhashedByPausingAtFullSize(episode, byteCount: unhashed.count, store: store, context: context)

        var trusted: TrustedCompletedDownload?
        var thrown: (any Error)?
        do {
            trusted = try await TrustedCompletedDownload.ensure(
                for: episode,
                downloads: store,
                modelContext: context,
                onWaitStarted: {},
                measure: { fileURL in
                    if failure == .fileGone {
                        try FileManager.default.removeItem(at: fileURL)
                    }
                    throw CocoaError(.fileReadUnknown)
                }
            )
        } catch {
            thrown = error
        }

        switch failure {
        case .readError:
            #expect((thrown as? CocoaError)?.code == .fileReadUnknown)
            #expect(trusted == nil)
            #expect(downloader.requestCount == 1)
            let record = try #require(store.record(for: episode.episodeID))
            #expect(record.state == .completed)
            #expect(record.sourceFileSHA256.isEmpty)
        case .fileGone:
            #expect(thrown == nil)
            #expect(downloader.requestCount == 2)
            #expect(try trusted.map { try Data(contentsOf: $0.fileURL) } == redownloaded)
            #expect(store.completedSourceIdentity(for: episode.episodeID)?.sha256 == OpenCastSHA256.hash(redownloaded))
        }
    }

    private func completeUnhashedByPausingAtFullSize(
        _ episode: EpisodeListItemSnapshot,
        byteCount: Int,
        store: DownloadStore,
        context: ModelContext
    ) async throws {
        store.startDownload(for: episode, modelContext: context)
        #expect(await waitUntil {
            store.record(for: episode.episodeID)?.state == .downloading
                && store.byteProgress(for: episode.episodeID)?.bytesReceived == Int64(byteCount)
        })
        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)
        let record = try #require(store.record(for: episode.episodeID))
        try #require(record.state == .completed)
        try #require(record.sourceFileSHA256.isEmpty)
    }

    @Test("An extension-less enclosure completes under the extension its bytes prove")
    func extensionlessEnclosureCompletesUnderSniffedExtension() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let audio = EpisodeDownloadAudioFixtures.taggedMP3
        let downloader = ChunkedEpisodeAudioDownloader(chunks: [audio.prefix(5), audio.dropFirst(5)])
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "extensionless", audioURL: Self.extensionlessAudioURL)

        store.startDownload(for: episode, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(store.record(for: episode.episodeID))
        let relativePath = try #require(record.localRelativePath)
        #expect(record.state == .completed)
        #expect(relativePath.hasSuffix(".mp3"))
        #expect(try Data(contentsOf: fileStore.fileURL(relativePath: relativePath)) == audio)
        #expect(try downloadsDirectoryFileNames(fileStore) == ["extensionless.mp3"])
    }

    @Test("An unsniffable extension-less enclosure takes its Content-Disposition extension")
    func unsniffableEnclosureTakesSuggestedFilenameExtension() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let downloader = ChunkedEpisodeAudioDownloader(
            chunks: [Data("no recognizable header".utf8)],
            metadata: EpisodeDownloadResponseMetadata(
                entityTag: nil,
                lastModified: nil,
                suggestedFilename: "a.m4a",
                mimeType: "application/octet-stream"
            )
        )
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "extensionless-named", audioURL: Self.extensionlessAudioURL)

        store.startDownload(for: episode, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(store.record(for: episode.episodeID))
        #expect(record.state == .completed)
        #expect(record.localRelativePath?.hasSuffix(".m4a") == true)
        #expect(try downloadsDirectoryFileNames(fileStore) == ["extensionless-named.m4a"])
    }

    @Test("A pause after an extension-less enclosure's final bytes still settles the extension")
    func pauseAfterFinalBytesSettlesExtension() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let audio = EpisodeDownloadAudioFixtures.taggedMP3
        let store = DownloadStore(
            downloader: CompletedBytesHangingEpisodeAudioDownloader(data: audio),
            fileStore: fileStore
        )
        let episode = makeEpisode(episodeID: "extensionless-paused-complete", audioURL: Self.extensionlessAudioURL)

        store.startDownload(for: episode, modelContext: context)
        #expect(await waitUntil {
            store.record(for: episode.episodeID)?.state == .downloading
                && store.byteProgress(for: episode.episodeID)?.bytesReceived == Int64(audio.count)
        })
        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(store.record(for: episode.episodeID))
        #expect(record.state == .completed)
        #expect(record.localRelativePath?.hasSuffix(".mp3") == true)
        #expect(try downloadsDirectoryFileNames(fileStore) == ["extensionless-paused-complete.mp3"])
    }

    @Test("A pause after an unsniffable enclosure's final bytes settles from the response hints")
    func pauseAfterFinalBytesSettlesFromResponseHints() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let audio = Data("no recognizable header".utf8)
        let store = DownloadStore(
            downloader: CompletedBytesHangingEpisodeAudioDownloader(
                data: audio,
                metadata: EpisodeDownloadResponseMetadata(
                    entityTag: nil,
                    lastModified: nil,
                    suggestedFilename: nil,
                    mimeType: "audio/x-m4a"
                )
            ),
            fileStore: fileStore
        )
        let episode = makeEpisode(episodeID: "extensionless-paused-hinted", audioURL: Self.extensionlessAudioURL)

        store.startDownload(for: episode, modelContext: context)
        #expect(await waitUntil {
            store.record(for: episode.episodeID)?.state == .downloading
                && store.byteProgress(for: episode.episodeID)?.bytesReceived == Int64(audio.count)
        })
        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(store.record(for: episode.episodeID))
        #expect(record.state == .completed)
        #expect(record.localRelativePath?.hasSuffix(".m4a") == true)
        #expect(try downloadsDirectoryFileNames(fileStore) == ["extensionless-paused-hinted.m4a"])
    }

    @Test("Pausing and resuming an extension-less enclosure leaves one file named for its bytes")
    func pauseResumeExtensionlessEnclosureSettlesOnce() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let firstChunk = EpisodeDownloadAudioFixtures.taggedMP3
        let downloader = ResumableGatedEpisodeAudioDownloader(firstChunk: firstChunk)
        let store = DownloadStore(downloader: downloader, fileStore: fileStore)
        let episode = makeEpisode(episodeID: "extensionless-resume", audioURL: Self.extensionlessAudioURL)

        store.startDownload(for: episode, modelContext: context)
        #expect(await waitUntil {
            store.byteProgress(for: episode.episodeID)?.bytesReceived == Int64(firstChunk.count)
        })
        store.pauseDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)
        try #require(store.record(for: episode.episodeID)?.state == .paused)

        store.resumeDownload(episodeID: episode.episodeID, modelContext: context)
        try await store.waitForDownload(episodeID: episode.episodeID)

        let record = try #require(store.record(for: episode.episodeID))
        let relativePath = try #require(record.localRelativePath)
        #expect(record.state == .completed)
        #expect(relativePath.hasSuffix(".mp3"))
        #expect(try Data(contentsOf: fileStore.fileURL(relativePath: relativePath)) == firstChunk + Data("def".utf8))
        #expect(try downloadsDirectoryFileNames(fileStore) == ["extensionless-resume.mp3"])
    }

    @Test("Launch reconciliation renames a completed download whose bytes classify")
    func reconcileRenamesClassifiableCompletedDownload() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let audio = EpisodeDownloadAudioFixtures.taggedMP3
        let inserted = try insertCompletedDownload(
            episodeID: "repair-classified",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: Self.extensionlessAudioURL)),
            data: audio,
            fileStore: fileStore,
            context: context
        )
        inserted.sourceFileSHA256 = OpenCastSHA256.hash(audio)
        let storedPath = try #require(inserted.localRelativePath)
        try #require(storedPath.hasSuffix(".audio"))
        try context.save()

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let record = try #require(store.record(for: "repair-classified"))
        let repairedPath = try #require(record.localRelativePath)
        #expect(store.lastErrorMessage == nil)
        #expect(record.state == .completed)
        #expect(repairedPath.hasSuffix(".mp3"))
        #expect(try Data(contentsOf: fileStore.fileURL(relativePath: repairedPath)) == audio)
        #expect(!fileStore.fileExists(relativePath: storedPath))
        #expect(record.sourceFileSHA256 == OpenCastSHA256.hash(audio))
        #expect(store.completedSourceIdentity(for: "repair-classified") != nil)
    }

    @Test("Launch reconciliation leaves an unclassifiable completed download alone")
    func reconcileLeavesUnclassifiableCompletedDownload() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let inserted = try insertCompletedDownload(
            episodeID: "repair-unclassified",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: Self.extensionlessAudioURL)),
            fileStore: fileStore,
            context: context
        )
        let storedPath = try #require(inserted.localRelativePath)
        try context.save()

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let record = try #require(store.record(for: "repair-unclassified"))
        #expect(store.lastErrorMessage == nil)
        #expect(record.state == .completed)
        #expect(record.localRelativePath == storedPath)
        #expect(fileStore.fileExists(relativePath: storedPath))
    }

    @Test("Launch reconciliation re-points a completed record at its renamed sibling")
    func reconcileRepointsCompletedRecordAtRenamedSibling() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let audio = EpisodeDownloadAudioFixtures.taggedMP3
        let inserted = try insertCompletedDownload(
            episodeID: "repair-sibling",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: Self.extensionlessAudioURL)),
            data: audio,
            fileStore: fileStore,
            context: context
        )
        inserted.sourceFileSHA256 = OpenCastSHA256.hash(audio)
        let storedPath = try #require(inserted.localRelativePath)
        // The launch repair renamed the file and died before saving the record.
        let siblingURL = fileStore.downloadsDirectory.appending(path: "repair-sibling.mp3")
        try FileManager.default.moveItem(at: fileStore.fileURL(relativePath: storedPath), to: siblingURL)
        try context.save()

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let record = try #require(store.record(for: "repair-sibling"))
        let repairedPath = try #require(record.localRelativePath)
        #expect(record.state == .completed)
        #expect(repairedPath.hasSuffix(".mp3"))
        #expect(try Data(contentsOf: fileStore.fileURL(relativePath: repairedPath)) == audio)
        #expect(store.completedSourceIdentity(for: "repair-sibling")?.sha256 == OpenCastSHA256.hash(audio))
    }

    @Test("Launch reconciliation does not adopt an equal-size sibling whose bytes miss the recorded hash")
    func reconcileIgnoresSiblingWithOtherBytes() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let audio = EpisodeDownloadAudioFixtures.taggedMP3
        let inserted = try insertCompletedDownload(
            episodeID: "repair-other-bytes",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: Self.extensionlessAudioURL)),
            data: audio,
            fileStore: fileStore,
            context: context
        )
        inserted.sourceFileSHA256 = OpenCastSHA256.hash(audio)
        let storedPath = try #require(inserted.localRelativePath)
        try FileManager.default.removeItem(at: fileStore.fileURL(relativePath: storedPath))
        // An earlier download kept under the same stem, with the same length.
        var staleAudio = audio
        staleAudio[staleAudio.endIndex - 1] ^= 0xFF
        let siblingURL = fileStore.downloadsDirectory.appending(path: "repair-other-bytes.mp3")
        try staleAudio.write(to: siblingURL, options: .atomic)
        try context.save()

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let record = try #require(store.record(for: "repair-other-bytes"))
        #expect(record.state == .missing)
        #expect(record.localRelativePath == storedPath)
        #expect(try Data(contentsOf: siblingURL) == staleAudio)
    }

    @Test("A download that completes while launch reconciliation probes keeps its record")
    func reconcileSkipsVerdictsForReplacedRecords() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let staleAudio = EpisodeDownloadAudioFixtures.taggedMP3 + Data("stale".utf8)
        let inserted = try insertCompletedDownload(
            episodeID: "replaced-during-probe",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: Self.extensionlessAudioURL)),
            data: staleAudio,
            fileStore: fileStore,
            context: context
        )
        inserted.sourceFileSHA256 = OpenCastSHA256.hash(staleAudio)
        let storedPath = try #require(inserted.localRelativePath)
        try FileManager.default.removeItem(at: fileStore.fileURL(relativePath: storedPath))
        // An equal-size sibling with other bytes: the probe's verdict is
        // `.markMissing`.
        var siblingAudio = staleAudio
        siblingAudio[siblingAudio.endIndex - 1] ^= 0xFF
        try siblingAudio.write(
            to: fileStore.downloadsDirectory.appending(path: "replaced-during-probe.mp3"),
            options: .atomic
        )
        try context.save()

        let freshAudio = EpisodeDownloadAudioFixtures.taggedMP3 + Data("fresh download".utf8)
        let store = DownloadStore(
            downloader: ChunkedEpisodeAudioDownloader(chunks: [freshAudio]),
            fileStore: fileStore
        )
        let episode = makeEpisode(episodeID: "replaced-during-probe", audioURL: Self.extensionlessAudioURL)
        store.afterReconcileProbesForTesting = {
            store.startDownload(for: episode, modelContext: context)
            try? await store.waitForDownload(episodeID: episode.episodeID)
        }
        await store.load(modelContext: context)

        let record = try #require(store.record(for: episode.episodeID))
        let relativePath = try #require(record.localRelativePath)
        #expect(record.state == .completed)
        #expect(record.sourceFileSHA256 == OpenCastSHA256.hash(freshAudio))
        #expect(try Data(contentsOf: fileStore.fileURL(relativePath: relativePath)) == freshAudio)
    }

    @Test("Launch reconciliation never repairs two colliding stems onto one name")
    func reconcileReservesRepairTargetsAcrossCollidingStems() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        // "collide x" and "collide-x" share the stem "collide-x"; the two
        // enclosures differ only in their non-audio extensions.
        let audioByEpisodeID = [
            "collide x": EpisodeDownloadAudioFixtures.taggedMP3 + Data("first".utf8),
            "collide-x": EpisodeDownloadAudioFixtures.taggedMP3 + Data("second".utf8),
        ]
        let sourceURLByEpisodeID = [
            "collide x": try #require(URL(string: "https://example.com/get/first")),
            "collide-x": try #require(URL(string: "https://example.com/get/second.php")),
        ]
        for (episodeID, audio) in audioByEpisodeID {
            _ = try insertCompletedDownload(
                episodeID: episodeID,
                podcastID: "https://example.com/feed.xml",
                sourceAudioURL: try #require(sourceURLByEpisodeID[episodeID]),
                data: audio,
                fileStore: fileStore,
                context: context
            )
        }
        try context.save()

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let records = try audioByEpisodeID.keys.map { try #require(store.record(for: $0)) }
        let paths = records.compactMap(\.localRelativePath)
        #expect(Set(paths).count == 2)
        #expect(paths.count { $0.hasSuffix(".mp3") } == 1)
        for record in records {
            let relativePath = try #require(record.localRelativePath)
            #expect(record.state == .completed)
            #expect(try Data(contentsOf: fileStore.fileURL(relativePath: relativePath))
                == audioByEpisodeID[record.episodeID])
        }
    }

    @Test("Launch reconciliation does not adopt a sibling of the wrong size")
    func reconcileIgnoresWrongSizeSibling() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let inserted = try insertCompletedDownload(
            episodeID: "repair-wrong-size",
            podcastID: "https://example.com/feed.xml",
            sourceAudioURL: try #require(URL(string: Self.extensionlessAudioURL)),
            data: Data("ID3 our audio".utf8),
            fileStore: fileStore,
            context: context
        )
        let storedPath = try #require(inserted.localRelativePath)
        try FileManager.default.removeItem(at: fileStore.fileURL(relativePath: storedPath))
        let foreignAudio = Data("ID3 somebody else's longer audio".utf8)
        let siblingURL = fileStore.downloadsDirectory.appending(path: "repair-wrong-size.mp3")
        try foreignAudio.write(to: siblingURL, options: .atomic)
        try context.save()

        let store = DownloadStore(fileStore: fileStore)
        await store.load(modelContext: context)

        let record = try #require(store.record(for: "repair-wrong-size"))
        #expect(record.state == .missing)
        #expect(record.localRelativePath == storedPath)
        #expect(try Data(contentsOf: siblingURL) == foreignAudio)
    }

    private static let extensionlessAudioURL = "https://example.com/get/abc?file=track.mp3"

    private func downloadsDirectoryFileNames(_ fileStore: EpisodeDownloadFileStore) throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            at: fileStore.downloadsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).map(\.lastPathComponent).sorted()
    }

    private func makeEpisode(episodeID: String) -> EpisodeListItemSnapshot {
        makeEpisode(episodeID: episodeID, audioURL: "https://example.com/\(episodeID).mp3")
    }

    private func makeEpisode(episodeID: String, audioURL: String?) -> EpisodeListItemSnapshot {
        .fixture(
            episodeID: episodeID,
            duration: 120,
            audioURL: audioURL,
            artworkURL: "https://example.com/art.jpg",
            guid: episodeID
        )
    }

    private func insertFeedAndDownload(
        feedURL: String,
        episodeID: String,
        fileStore: EpisodeDownloadFileStore,
        context: ModelContext
    ) throws -> String {
        context.insert(SubscriptionRecord(feedURL: feedURL, title: "Show \(episodeID)"))
        context.insert(PodcastCacheRecord(feedURL: feedURL, title: "Show \(episodeID)"))
        context.insert(
            EpisodeCacheRecord(
                episodeID: episodeID,
                podcastID: feedURL,
                podcastTitle: "Show \(episodeID)",
                title: "Episode \(episodeID)",
                audioURL: "https://example.com/\(episodeID).mp3"
            )
        )
        _ = try insertCompletedDownload(
            episodeID: episodeID,
            podcastID: feedURL,
            sourceAudioURL: URL(string: "https://example.com/\(episodeID).mp3")!,
            fileStore: fileStore,
            context: context
        )

        return fileStore.relativePath(
            episodeID: episodeID,
            sourceAudioURL: URL(string: "https://example.com/\(episodeID).mp3")!
        )
    }

    @discardableResult
    private func insertCompletedDownload(
        episodeID: String,
        podcastID: String,
        sourceAudioURL: URL,
        data: Data? = nil,
        fileStore: EpisodeDownloadFileStore,
        context: ModelContext
    ) throws -> EpisodeDownloadRecord {
        let relativePath = fileStore.relativePath(episodeID: episodeID, sourceAudioURL: sourceAudioURL)
        let fileURL = fileStore.fileURL(relativePath: relativePath)
        let data = data ?? Data("downloaded \(episodeID)".utf8)
        try fileStore.prepareDownloadsDirectory()
        try data.write(to: fileURL, options: .atomic)
        let record = EpisodeDownloadRecord(
            episodeID: episodeID,
            podcastID: podcastID,
            sourceAudioURL: sourceAudioURL.absoluteString,
            localRelativePath: relativePath,
            state: .completed,
            bytesReceived: Int64(data.count),
            bytesExpected: Int64(data.count),
            completedAt: .now
        )
        record.sourceFileSHA256 = OpenCastSHA256.hash(data)
        context.insert(record)
        return record
    }

    @discardableResult
    private func writeCompletedTranscript(
        for record: EpisodeDownloadRecord,
        sourceFileSHA256: String? = nil,
        fileStore: EpisodeTranscriptFileStore,
        context: ModelContext
    ) throws -> String {
        let text = "Welcome back to the show."
        let document = EpisodeTranscriptDocument(
            schemaVersion: EpisodeTranscriptDocument.currentSchemaVersion,
            episodeID: record.episodeID,
            podcastID: record.podcastID,
            sourceAudioURL: record.sourceAudioURL,
            sourceFileByteCount: record.bytesReceived,
            sourceFileSHA256: sourceFileSHA256 ?? record.sourceFileSHA256,
            modelIdentifier: "model",
            modelVersion: "v1",
            modelTreeSHA256: "tree-sha",
            languageCode: "en",
            audioDuration: 120,
            checkpoints: [],
            segments: [
                OpenCastTranscriptSegment(
                    id: 0,
                    start: 0,
                    end: 5,
                    text: text,
                    avgLogProbability: -0.1,
                    noSpeechProbability: 0.01
                )
            ],
            text: text,
            timings: EpisodeTranscriptTimings(),
            createdAt: .now,
            updatedAt: .now
        )
        let fingerprint = fileStore.fingerprint(
            sourceFileSHA256: document.sourceFileSHA256,
            modelIdentifier: document.modelIdentifier,
            modelVersion: document.modelVersion,
            modelTreeSHA256: document.modelTreeSHA256
        )
        let relativePath = fileStore.relativePath(episodeID: document.episodeID, fingerprint: fingerprint)
        try fileStore.write(document, relativePath: relativePath)
        context.insert(EpisodeTranscriptRecord(
            episodeID: document.episodeID,
            podcastID: document.podcastID,
            sourceAudioURL: document.sourceAudioURL,
            sourceFileByteCount: document.sourceFileByteCount,
            sourceFileSHA256: document.sourceFileSHA256,
            modelIdentifier: document.modelIdentifier,
            modelVersion: document.modelVersion,
            modelTreeSHA256: document.modelTreeSHA256,
            languageCode: document.languageCode,
            state: .completed,
            audioDuration: document.audioDuration,
            completedDuration: document.audioDuration,
            transcriptRelativePath: relativePath,
            createdAt: document.createdAt,
            updatedAt: document.updatedAt
        ))
        try context.save()
        return relativePath
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "OpenCastDownloadTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeCacheFixture(in directory: URL, fileName: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: directory.appending(path: fileName), options: .atomic)
    }
}

enum DownloadHashFailure: CaseIterable, Sendable {
    case readError
    case fileGone
}

private struct ChunkedEpisodeAudioDownloader: EpisodeAudioDownloading {
    let chunks: [Data]
    var metadata = EpisodeDownloadResponseMetadata(entityTag: nil, lastModified: nil)

    @concurrent
    func download(
        from sourceURL: URL,
        to temporaryURL: URL,
        resume: EpisodeDownloadResumeContext?,
        onResponseMetadata: @escaping @MainActor @Sendable (EpisodeDownloadResponseMetadata) -> Void,
        progress: @escaping @MainActor @Sendable (_ bytesReceived: Int64, _ bytesExpected: Int64?) -> Void
    ) async throws {
        await onResponseMetadata(metadata)
        FileManager.default.createFile(atPath: temporaryURL.path, contents: nil)
        let fileHandle = try FileHandle(forWritingTo: temporaryURL)
        defer {
            try? fileHandle.close()
        }

        let expectedBytes = Int64(chunks.reduce(0) { $0 + $1.count })
        var receivedBytes: Int64 = 0
        for chunk in chunks {
            try Task.checkCancellation()
            try fileHandle.write(contentsOf: chunk)
            receivedBytes += Int64(chunk.count)
            await progress(receivedBytes, expectedBytes)
        }
    }
}

private struct HangingEpisodeAudioDownloader: EpisodeAudioDownloading {
    @concurrent
    func download(
        from sourceURL: URL,
        to temporaryURL: URL,
        resume: EpisodeDownloadResumeContext?,
        onResponseMetadata: @escaping @MainActor @Sendable (EpisodeDownloadResponseMetadata) -> Void,
        progress: @escaping @MainActor @Sendable (_ bytesReceived: Int64, _ bytesExpected: Int64?) -> Void
    ) async throws {
        await onResponseMetadata(EpisodeDownloadResponseMetadata(entityTag: nil, lastModified: nil))
        try Data("partial".utf8).write(to: temporaryURL, options: .atomic)
        await progress(7, 100)

        while true {
            try Task.checkCancellation()
            try await Task.sleep(for: .seconds(1))
        }
    }
}

private struct CompletedBytesHangingEpisodeAudioDownloader: EpisodeAudioDownloading {
    var data: Data
    var metadata = EpisodeDownloadResponseMetadata(entityTag: nil, lastModified: nil)

    @concurrent
    func download(
        from sourceURL: URL,
        to temporaryURL: URL,
        resume: EpisodeDownloadResumeContext?,
        onResponseMetadata: @escaping @MainActor @Sendable (EpisodeDownloadResponseMetadata) -> Void,
        progress: @escaping @MainActor @Sendable (_ bytesReceived: Int64, _ bytesExpected: Int64?) -> Void
    ) async throws {
        await onResponseMetadata(metadata)
        try data.write(to: temporaryURL, options: .atomic)
        await progress(Int64(data.count), Int64(data.count))
        while true {
            try Task.checkCancellation()
            try await Task.sleep(for: .seconds(1))
        }
    }
}

nonisolated private final class SequencedEpisodeAudioDownloader: EpisodeAudioDownloading, @unchecked Sendable {
    enum Step: Sendable {
        case holdAtFullSize(Data)
        case complete(Data)
    }

    struct Exhausted: Error {}

    private let lock = NSLock()
    private var remainingSteps: [Step]
    private var storedOffsets: [Int64] = []

    init(steps: [Step]) {
        remainingSteps = steps
    }

    var requestCount: Int { lock.withLock { storedOffsets.count } }
    var requestOffsets: [Int64] { lock.withLock { storedOffsets } }

    @concurrent
    func download(
        from sourceURL: URL,
        to temporaryURL: URL,
        resume: EpisodeDownloadResumeContext?,
        onResponseMetadata: @escaping @MainActor @Sendable (EpisodeDownloadResponseMetadata) -> Void,
        progress: @escaping @MainActor @Sendable (_ bytesReceived: Int64, _ bytesExpected: Int64?) -> Void
    ) async throws {
        let step = lock.withLock { () -> Step? in
            storedOffsets.append(resume?.offset ?? 0)
            return remainingSteps.isEmpty ? nil : remainingSteps.removeFirst()
        }
        guard let step else {
            throw Exhausted()
        }
        await onResponseMetadata(EpisodeDownloadResponseMetadata(entityTag: nil, lastModified: nil))
        switch step {
        case .complete(let data):
            try data.write(to: temporaryURL, options: .atomic)
            await progress(Int64(data.count), Int64(data.count))
        case .holdAtFullSize(let data):
            try data.write(to: temporaryURL, options: .atomic)
            await progress(Int64(data.count), Int64(data.count))
            while true {
                try Task.checkCancellation()
                try await Task.sleep(for: .seconds(1))
            }
        }
    }
}

nonisolated private final class ResumableGatedEpisodeAudioDownloader: EpisodeAudioDownloading, @unchecked Sendable {
    private let lock = NSLock()
    private let firstChunk: Data
    private var requests: [EpisodeDownloadResumeContext?] = []

    init(firstChunk: Data = Data("abc".utf8)) {
        self.firstChunk = firstChunk
    }

    nonisolated func download(
        from sourceURL: URL,
        to temporaryURL: URL,
        resume: EpisodeDownloadResumeContext?,
        onResponseMetadata: @escaping @MainActor @Sendable (EpisodeDownloadResponseMetadata) -> Void,
        progress: @escaping @MainActor @Sendable (_ bytesReceived: Int64, _ bytesExpected: Int64?) -> Void
    ) async throws {
        record(resume: resume)
        await onResponseMetadata(EpisodeDownloadResponseMetadata(
            entityTag: "resume-etag",
            lastModified: "Wed, 01 Jul 2026 00:00:00 GMT"
        ))

        let secondChunk = Data("def".utf8)
        let totalByteCount = Int64(firstChunk.count + secondChunk.count)
        if resume == nil {
            try firstChunk.write(to: temporaryURL, options: .atomic)
            await progress(Int64(firstChunk.count), totalByteCount)
            while true {
                try Task.checkCancellation()
                try await Task.sleep(for: .seconds(1))
            }
        }

        let fileHandle = try FileHandle(forWritingTo: temporaryURL)
        defer {
            try? fileHandle.close()
        }
        try fileHandle.seekToEnd()
        try fileHandle.write(contentsOf: secondChunk)
        await progress(totalByteCount, totalByteCount)
    }

    var requestCount: Int { lock.withLock { requests.count } }

    nonisolated func resumeContexts() -> [EpisodeDownloadResumeContext] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return requests.compactMap { $0 }
    }

    private nonisolated func record(resume: EpisodeDownloadResumeContext?) {
        lock.lock()
        requests.append(resume)
        lock.unlock()
    }
}

nonisolated private final class SilentThenCompletingEpisodeAudioDownloader: EpisodeAudioDownloading, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedResumeContexts: [EpisodeDownloadResumeContext?] = []

    nonisolated func download(
        from sourceURL: URL,
        to temporaryURL: URL,
        resume: EpisodeDownloadResumeContext?,
        onResponseMetadata: @escaping @MainActor @Sendable (EpisodeDownloadResponseMetadata) -> Void,
        progress: @escaping @MainActor @Sendable (_ bytesReceived: Int64, _ bytesExpected: Int64?) -> Void
    ) async throws {
        let attempt = lock.withLock {
            recordedResumeContexts.append(resume)
            return recordedResumeContexts.count
        }
        if attempt == 1 {
            while true {
                try Task.checkCancellation()
                try await Task.sleep(for: .seconds(1))
            }
        }

        await onResponseMetadata(EpisodeDownloadResponseMetadata(entityTag: nil, lastModified: nil))
        try Data("abcdef".utf8).write(to: temporaryURL, options: .atomic)
        await progress(6, 6)
    }

    nonisolated func resumeContexts() -> [EpisodeDownloadResumeContext?] {
        lock.withLock { recordedResumeContexts }
    }
}

nonisolated private final class ResumeFailingOnceEpisodeAudioDownloader: EpisodeAudioDownloading, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedResumeOffsets: [Int64] = []

    nonisolated func download(
        from sourceURL: URL,
        to temporaryURL: URL,
        resume: EpisodeDownloadResumeContext?,
        onResponseMetadata: @escaping @MainActor @Sendable (EpisodeDownloadResponseMetadata) -> Void,
        progress: @escaping @MainActor @Sendable (_ bytesReceived: Int64, _ bytesExpected: Int64?) -> Void
    ) async throws {
        await onResponseMetadata(EpisodeDownloadResponseMetadata(
            entityTag: "resume-etag",
            lastModified: nil
        ))

        if resume == nil {
            try Data("abc".utf8).write(to: temporaryURL, options: .atomic)
            await progress(3, 6)
            while true {
                try Task.checkCancellation()
                try await Task.sleep(for: .seconds(1))
            }
        }

        let resumeAttempt = recordResumeAttempt(offset: resume?.offset ?? 0)
        let fileHandle = try FileHandle(forWritingTo: temporaryURL)
        defer {
            try? fileHandle.close()
        }
        try fileHandle.seekToEnd()
        if resumeAttempt == 1 {
            try fileHandle.write(contentsOf: Data("d".utf8))
            await progress(4, 6)
            throw URLError(.notConnectedToInternet)
        }

        try fileHandle.write(contentsOf: Data("ef".utf8))
        await progress(6, 6)
    }

    nonisolated func resumeOffsets() -> [Int64] {
        lock.withLock { recordedResumeOffsets }
    }

    private nonisolated func recordResumeAttempt(offset: Int64) -> Int {
        lock.withLock {
            recordedResumeOffsets.append(offset)
            return recordedResumeOffsets.count
        }
    }
}

private final class HangingDownloadTestURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var body = Data()
    nonisolated(unsafe) private static var expectedByteCount = 0

    static func configure(body: Data, expectedByteCount: Int) {
        lock.withLock {
            self.body = body
            self.expectedByteCount = expectedByteCount
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let fixture = Self.lock.withLock {
            (body: Self.body, expectedByteCount: Self.expectedByteCount)
        }
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": fixture.expectedByteCount.description]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fixture.body)
    }

    override func stopLoading() {
    }
}

private final class BodylessDownloadTestURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": "4096"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    override func stopLoading() {
    }
}

private final class HangingAutoDeleteEpisodeTranscriber: EpisodeTranscribing, @unchecked Sendable {
    func transcribe(
        _ request: EpisodeTranscriptionRunRequest
    ) -> AsyncThrowingStream<EpisodeTranscriptionRunEvent, Error> {
        AsyncThrowingStream { _ in }
    }

    func unload() async {
    }
}

@MainActor
private final class KeepLimitFixture {
    static let showA = "https://example.com/feed.xml"
    static let showB = "https://example.com/other-feed.xml"
    private static let base = Date(timeIntervalSince1970: 1_780_000_000)

    let context: ModelContext
    let fileStore: EpisodeDownloadFileStore
    let downloads: DownloadStore
    let library: LibraryStore
    let appModel: OpenCastAppModel

    private init(
        context: ModelContext,
        fileStore: EpisodeDownloadFileStore,
        downloads: DownloadStore,
        library: LibraryStore,
        appModel: OpenCastAppModel
    ) {
        self.context = context
        self.fileStore = fileStore
        self.downloads = downloads
        self.library = library
        self.appModel = appModel
    }

    static func make(
        downloader: any EpisodeAudioDownloading = URLSessionEpisodeAudioDownloader(),
        downloadSettings: DownloadSettingsStore = DownloadSettingsStore(),
        transcriptions: EpisodeTranscriptionStore = EpisodeTranscriptionStore(),
        remoteTranscriptionJobStore: RemoteTranscriptionJobStore? = nil
    ) async throws -> KeepLimitFixture {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "OpenCastKeepLimitTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileStore = EpisodeDownloadFileStore(baseDirectory: directory)
        let downloads = DownloadStore(downloader: downloader, fileStore: fileStore)
        let library = LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory())
        // Pass-arming tests need the fake scheduler: the real one traps on a
        // second same-identifier registration in one host process.
        let appModel = OpenCastAppModel(
            library: library,
            downloads: downloads,
            downloadSettings: downloadSettings,
            transcriptions: transcriptions,
            remoteTranscriptionJobStore: remoteTranscriptionJobStore ?? RemoteTranscriptionJobStore(
                defaults: UserDefaults(suiteName: "KeepLimitFixture-\(UUID().uuidString)")!
            ),
            adFreePassBackgroundSession: EpisodeAdFreePassBackgroundSession(
                scheduler: FakeAdFreePassContinuedTaskScheduler()
            )
        )
        return KeepLimitFixture(
            context: ModelContext(container),
            fileStore: fileStore,
            downloads: downloads,
            library: library,
            appModel: appModel
        )
    }

    /// A nil `completedDay` stands for a record completed before the field
    /// existed.
    @discardableResult
    func insert(
        _ episodeID: String,
        podcastID: String,
        completedDay: Int?,
        createdDay: Int = 0
    ) throws -> EpisodeDownloadRecord {
        let sourceAudioURL = URL(string: "https://example.com/\(episodeID).mp3")!
        let relativePath = fileStore.relativePath(episodeID: episodeID, sourceAudioURL: sourceAudioURL)
        let data = Data("downloaded \(episodeID)".utf8)
        try fileStore.prepareDownloadsDirectory()
        try data.write(to: fileStore.fileURL(relativePath: relativePath), options: .atomic)
        let record = EpisodeDownloadRecord(
            episodeID: episodeID,
            podcastID: podcastID,
            sourceAudioURL: sourceAudioURL.absoluteString,
            localRelativePath: relativePath,
            state: .completed,
            bytesReceived: Int64(data.count),
            bytesExpected: Int64(data.count),
            completedAt: completedDay.map(Self.day),
            createdAt: Self.day(createdDay)
        )
        record.sourceFileSHA256 = OpenCastSHA256.hash(data)
        context.insert(record)
        return record
    }

    func reload() async throws {
        try context.save()
        await downloads.load(modelContext: context)
    }

    func episode(_ episodeID: String, podcastID: String) -> EpisodeListItemSnapshot {
        .fixture(
            episodeID: episodeID,
            podcastID: podcastID,
            audioURL: "https://example.com/\(episodeID).mp3",
            guid: episodeID
        )
    }

    func episodeIDs(for podcastID: String) -> [String] {
        downloads.records
            .filter { $0.podcastID == podcastID && $0.state == .completed }
            .map(\.episodeID)
            .sorted()
    }

    private static func day(_ day: Int) -> Date {
        base.addingTimeInterval(Double(day) * 86_400)
    }
}
