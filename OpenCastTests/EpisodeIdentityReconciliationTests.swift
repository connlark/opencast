import Foundation
import OpenCastCore
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Episode identity reconciliation")
struct EpisodeIdentityReconciliationTests {
    static let feedURL = "https://example.com/reconcile.xml"
    static let dateOne = Date(timeIntervalSince1970: 1_700_000_100)
    static let dateTwo = Date(timeIntervalSince1970: 1_700_000_200)

    @Test("Publisher-added GUIDs migrate progress, tombstone old IDs, and drop stale rows")
    func guidAddedMigratesProgress() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne),
            makeEpisode(guid: nil, audio: "https://example.com/audio/two.mp3", title: "Two", date: Self.dateTwo)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: "guid-one", audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne),
            makeEpisode(guid: "guid-two", audio: "https://example.com/audio/two.mp3", title: "Two", date: Self.dateTwo)
        ])
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v1, v2]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)

        let oldID = v1.episodes[0].id.rawValue
        let newID = v2.episodes[0].id.rawValue
        #expect(oldID != newID)
        context.insert(
            EpisodeProgressRecord(episodeID: oldID, podcastID: Self.feedURL, position: 300, duration: 900)
        )
        try context.save()

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        let progress = try context.fetch(FetchDescriptor<EpisodeProgressRecord>())
        #expect(progress.count == 1)
        #expect(progress.first?.episodeID == newID)
        #expect(progress.first?.position == 300)

        let tombstones = try context.fetch(FetchDescriptor<SyncTombstoneRecord>())
        #expect(tombstones.count == 2)
        #expect(tombstones.allSatisfy { $0.scope == SyncTombstoneScope.episodeProgress.rawValue })
        #expect(
            Set(tombstones.compactMap(\.episodeID)) == Set(v1.episodes.map(\.id.rawValue))
        )

        #expect(Set(store.episodes.map(\.episodeID)) == Set(v2.episodes.map(\.id.rawValue)))
    }

    @Test("A CDN move with stable GUIDs changes nothing")
    func stableGUIDsAreControl() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: "stable", audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: "stable", audio: "https://cdn.example.net/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        #expect(v1.episodes[0].id == v2.episodes[0].id)
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v1, v2]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        #expect(try context.fetch(FetchDescriptor<SyncTombstoneRecord>()).isEmpty)
        #expect(store.episodes.count == 1)
    }

    @Test("A GUID-less CDN move migrates via the title+date tier")
    func guidlessCDNMoveMigrates() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: "https://old-cdn.example.com/one.mp3", title: "One", date: Self.dateOne)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: "https://new-cdn.example.net/one.mp3", title: "One", date: Self.dateOne)
        ])
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v1, v2]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)
        context.insert(
            EpisodeProgressRecord(episodeID: v1.episodes[0].id.rawValue, podcastID: Self.feedURL, position: 120)
        )
        try context.save()

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        let progress = try context.fetch(FetchDescriptor<EpisodeProgressRecord>())
        #expect(progress.map(\.episodeID) == [v2.episodes[0].id.rawValue])
        #expect(store.episodes.map(\.episodeID) == [v2.episodes[0].id.rawValue])
    }

    @Test("A date appearing on an undated episode migrates via the title-only tier")
    func titleOnlyTierHealsDateShifts() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: nil, title: "Undated Special", date: nil)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: nil, title: "Undated Special", date: Self.dateOne)
        ])
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v1, v2]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)
        context.insert(
            EpisodeProgressRecord(episodeID: v1.episodes[0].id.rawValue, podcastID: Self.feedURL, position: 45)
        )
        try context.save()

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        let progress = try context.fetch(FetchDescriptor<EpisodeProgressRecord>())
        #expect(progress.map(\.episodeID) == [v2.episodes[0].id.rawValue])
    }

    @Test("Ambiguous matches migrate nothing and retain both departed rows")
    func ambiguousMatchesRetainBothRows() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: "https://example.com/audio/a.mp3", title: "Rerun", date: nil),
            makeEpisode(guid: nil, audio: "https://example.com/audio/b.mp3", title: "Rerun", date: nil)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: "rerun-guid", audio: "https://example.com/audio/c.mp3", title: "Rerun", date: Self.dateOne)
        ])
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v1, v2]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        #expect(try context.fetch(FetchDescriptor<SyncTombstoneRecord>()).isEmpty)
        #expect(store.episodes.count == 3)
    }

    @Test("A removed episode is never folded into a long-stable one at refresh")
    func removedEpisodeIsRetainedAtRefresh() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let stable = makeEpisode(
            guid: "stable-guid",
            audio: "https://example.com/audio/stable.mp3",
            title: "Episode 12",
            date: Self.dateOne
        )
        let removed = makeEpisode(guid: nil, audio: nil, title: "Episode 12", date: nil)
        let v1 = makeSnapshot(episodes: [stable, removed])
        let v2 = makeSnapshot(episodes: [stable])
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v1, v2]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        #expect(try context.fetch(FetchDescriptor<SyncTombstoneRecord>()).isEmpty)
        #expect(Set(store.episodes.map(\.episodeID)) == Set([stable.id.rawValue, removed.id.rawValue]))
    }

    @Test("A new edition reusing a departed edition's title takes none of its data")
    func reusedTitleKeepsEditionsApart() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let monday = makeEpisode(
            guid: "briefing-monday",
            audio: "https://example.com/audio/monday.mp3",
            title: "Morning Briefing",
            date: Date(timeIntervalSince1970: 1_700_460_000)
        )
        let tuesday = makeEpisode(
            guid: "briefing-tuesday",
            audio: "https://example.com/audio/tuesday.mp3",
            title: "Morning Briefing",
            date: Date(timeIntervalSince1970: 1_700_546_400)
        )
        let mondayID = monday.id.rawValue
        let tuesdayID = tuesday.id.rawValue
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [
                Self.feedURL: [makeSnapshot(episodes: [monday]), makeSnapshot(episodes: [tuesday])]
            ]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        let downloadFiles = EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
        let transcriptFiles = EpisodeTranscriptFileStore(baseDirectory: try makeTemporaryDirectory())
        store.episodeSidecarMigrators = [
            DownloadStore(fileStore: downloadFiles),
            EpisodeTranscriptionStore(fileStore: transcriptFiles)
        ]
        try await store.subscribe(to: Self.feedURL, modelContext: context)

        let audio = Data("monday-audio".utf8)
        let audioPath = downloadFiles.relativePath(
            episodeID: mondayID,
            sourceAudioURL: URL(string: "https://example.com/audio/monday.mp3")!
        )
        try downloadFiles.prepareDownloadsDirectory()
        try audio.write(to: downloadFiles.fileURL(relativePath: audioPath))
        let transcriptPath = transcriptFiles.relativePath(episodeID: mondayID, fingerprint: "monday")
        let transcriptURL = transcriptFiles.fileURL(relativePath: transcriptPath)
        try FileManager.default.createDirectory(
            at: transcriptURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: transcriptURL)
        context.insert(
            EpisodeProgressRecord(
                episodeID: mondayID,
                podcastID: Self.feedURL,
                position: 120,
                duration: 120,
                isPlayed: true
            )
        )
        context.insert(
            EpisodeDownloadRecord(
                episodeID: mondayID,
                podcastID: Self.feedURL,
                sourceAudioURL: "https://example.com/audio/monday.mp3",
                localRelativePath: audioPath,
                state: .completed,
                bytesReceived: Int64(audio.count)
            )
        )
        context.insert(
            EpisodeTranscriptRecord(
                episodeID: mondayID,
                podcastID: Self.feedURL,
                sourceAudioURL: "https://example.com/audio/monday.mp3",
                state: .completed,
                transcriptRelativePath: transcriptPath
            )
        )
        try context.save()

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        #expect(store.progressRecord(for: tuesdayID) == nil)
        #expect(try context.fetch(FetchDescriptor<EpisodeProgressRecord>()).map(\.episodeID) == [mondayID])
        #expect(try context.fetch(FetchDescriptor<EpisodeDownloadRecord>()).map(\.episodeID) == [mondayID])
        #expect(try context.fetch(FetchDescriptor<EpisodeTranscriptRecord>()).map(\.episodeID) == [mondayID])
        #expect(try context.fetch(FetchDescriptor<SyncTombstoneRecord>()).isEmpty)
        #expect(Set(store.episodes.map(\.episodeID)) == [mondayID, tuesdayID])
    }

    @Test(
        "A shared audio URL identifies a correction unless both the GUID and publication time change",
        arguments: [
            (guid: "first" as String?, published: 100.0 as TimeInterval?, migrations: 0),
            (guid: "first", published: 200.0, migrations: 1),
            (guid: "first", published: nil, migrations: 1),
            (guid: nil, published: 100.0, migrations: 1)
        ]
    )
    func sharedAudioAcrossReleases(guid: String?, published: TimeInterval?, migrations: Int) async {
        let audio = "https://example.com/repeat.mp3"
        let matches = await EpisodeIdentityReconciler.matchesConcurrently(
            departed: [.init(
                episodeID: "old", guid: guid, audioURL: audio, title: "Story",
                publishedAt: published.map(Date.init(timeIntervalSince1970:))
            )],
            successors: [.init(
                episodeID: "new", guid: "second", audioURL: audio, title: "Story revisited",
                publishedAt: Date(timeIntervalSince1970: 200)
            )]
        )
        #expect(matches.count == migrations)
    }

    @Test("Only a unique title-based identity can follow a changed date and newly added GUID")
    func titleFallbackRespectsOriginalIdentityAndAmbiguity() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let old = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: nil, title: "Special", date: nil),
            makeEpisode(guid: "old-news", audio: nil, title: "News", date: Self.dateOne),
            makeEpisode(guid: nil, audio: "https://example.com/old.mp3", title: "Sports", date: Self.dateOne),
            makeEpisode(guid: nil, audio: nil, title: "Weather", date: nil),
            makeEpisode(guid: "old-weather", audio: nil, title: "Weather", date: Self.dateOne)
        ])
        let new = makeSnapshot(episodes: [
            makeEpisode(guid: "special", audio: nil, title: "Special", date: Self.dateTwo),
            makeEpisode(guid: "news", audio: nil, title: "News", date: Self.dateTwo),
            makeEpisode(guid: "sports", audio: nil, title: "Sports", date: Self.dateTwo),
            makeEpisode(guid: "weather", audio: nil, title: "Weather", date: Self.dateTwo)
        ])
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [old, new]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        let tombstones = try context.fetch(FetchDescriptor<SyncTombstoneRecord>())
        #expect(tombstones.map(\.episodeID) == [old.episodes[0].id.rawValue])
    }

    @Test("Migration merges onto existing successor progress deterministically")
    func migrationMergesOntoExistingSuccessorProgress() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: "guid-one", audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        let oldID = v1.episodes[0].id.rawValue
        let newID = v2.episodes[0].id.rawValue
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v1, v2]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)
        context.insert(
            EpisodeProgressRecord(
                episodeID: oldID,
                podcastID: Self.feedURL,
                position: 100,
                updatedAt: Date(timeIntervalSince1970: 1_750_000_000),
                dedupeUUID: "bbbbbbbb"
            )
        )
        context.insert(
            EpisodeProgressRecord(
                episodeID: newID,
                podcastID: Self.feedURL,
                position: 250,
                updatedAt: Date(timeIntervalSince1970: 1_750_000_500),
                dedupeUUID: "aaaaaaaa"
            )
        )
        try context.save()

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        let progress = try context.fetch(FetchDescriptor<EpisodeProgressRecord>())
        #expect(progress.count == 1)
        #expect(progress.first?.episodeID == newID)
        #expect(progress.first?.position == 250)
        #expect(progress.first?.dedupeUUID == "aaaaaaaa")
    }

    @Test("Migration carries the newest copy's archive onto the successor's kept row")
    func migrationCarriesTheNewestArchive() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: "guid-one", audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        let oldID = v1.episodes[0].id.rawValue
        let newID = v2.episodes[0].id.rawValue
        let archivedAt = Date(timeIntervalSince1970: 1_750_000_900)
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v1, v2]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)
        context.insert(
            EpisodeProgressRecord(
                episodeID: oldID,
                podcastID: Self.feedURL,
                position: 100,
                archivedAt: archivedAt,
                updatedAt: archivedAt,
                dedupeUUID: "bbbbbbbb"
            )
        )
        context.insert(
            EpisodeProgressRecord(
                episodeID: newID,
                podcastID: Self.feedURL,
                position: 250,
                updatedAt: Date(timeIntervalSince1970: 1_750_000_500),
                dedupeUUID: "aaaaaaaa"
            )
        )
        try context.save()

        await store.refresh(feedURL: Self.feedURL, modelContext: context)

        let progress = try context.fetch(FetchDescriptor<EpisodeProgressRecord>())
        #expect(progress.count == 1)
        #expect(progress.first?.episodeID == newID)
        #expect(progress.first?.dedupeUUID == "aaaaaaaa")
        #expect(progress.first?.archivedAt == archivedAt)
        #expect(store.archivedEpisodeIDs == [newID])
    }

    @Test("Migrated progress survives the sync repairer's tombstone pass")
    func migratedProgressSurvivesRepair() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: "guid-one", audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        let newID = v2.episodes[0].id.rawValue
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v1, v2]]),
            localCache: SQLiteLocalLibraryCacheStore.inMemory()
        )
        try await store.subscribe(to: Self.feedURL, modelContext: context)
        context.insert(
            EpisodeProgressRecord(episodeID: v1.episodes[0].id.rawValue, podcastID: Self.feedURL, position: 60)
        )
        try context.save()

        await store.refresh(feedURL: Self.feedURL, modelContext: context)
        let repairResult = try await store.repairSyncDuplicates(modelContext: context)

        #expect(repairResult.tombstonedProgressRecordsDeleted == 0)
        let progress = try context.fetch(FetchDescriptor<EpisodeProgressRecord>())
        #expect(progress.map(\.episodeID) == [newID])
        #expect(try context.fetch(FetchDescriptor<SyncTombstoneRecord>()).count == 1)
    }

    @Test("The manual merge sweep heals an already-duplicated library")
    func manualMergeSweepHealsDuplicatedLibrary() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: nil, audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: "guid-one", audio: "https://example.com/audio/one.mp3", title: "One", date: Self.dateOne)
        ])
        let oldID = v1.episodes[0].id.rawValue
        let newID = v2.episodes[0].id.rawValue
        let cache = SQLiteLocalLibraryCacheStore.inMemory()
        try await cache.upsertCache(from: v1, refreshedAt: Date(timeIntervalSince1970: 1_750_000_000))
        try await cache.upsertCache(from: v2, refreshedAt: Date(timeIntervalSince1970: 1_750_000_100))
        let store = LibraryStore(
            feedService: SequencedStubFeedService(snapshots: [Self.feedURL: [v2]]),
            localCache: cache
        )
        context.insert(SubscriptionRecord(feedURL: Self.feedURL, title: "Reconciled Show"))
        context.insert(EpisodeProgressRecord(episodeID: oldID, podcastID: Self.feedURL, position: 500))
        try context.save()
        await store.load(modelContext: context)
        #expect(store.episodes.count == 2)

        let result = try await store.mergeDuplicateEpisodes(modelContext: context)

        #expect(result.feedsProcessed == 1)
        #expect(result.episodesMigrated == 1)
        #expect(result.failedFeedURLs.isEmpty)
        let progress = try context.fetch(FetchDescriptor<EpisodeProgressRecord>())
        #expect(progress.map(\.episodeID) == [newID])
        #expect(store.episodes.map(\.episodeID) == [newID])
        #expect(try context.fetch(FetchDescriptor<SyncTombstoneRecord>()).compactMap(\.episodeID) == [oldID])
    }

    // MARK: - Sidecar migration

    @Test("Download records and files re-key onto the successor ID")
    func downloadSidecarMigration() async throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory)
        let store = DownloadStore(fileStore: fileStore)
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)

        let audioData = Data("audio-bytes".utf8)
        let oldRelativePath = fileStore.relativePath(
            episodeID: "old-episode-id",
            sourceAudioURL: URL(string: "https://example.com/audio/file.mp3")!
        )
        try fileStore.prepareDownloadsDirectory()
        try audioData.write(to: fileStore.fileURL(relativePath: oldRelativePath))
        let record = EpisodeDownloadRecord(
            episodeID: "old-episode-id",
            podcastID: "https://example.com/old-feed.xml",
            sourceAudioURL: "https://example.com/audio/file.mp3",
            localRelativePath: oldRelativePath,
            state: .completed,
            bytesReceived: Int64(audioData.count),
            bytesExpected: Int64(audioData.count)
        )
        context.insert(record)
        try context.save()
        await store.load(modelContext: context)

        try store.migrateEpisodeSidecars(
            from: "old-episode-id",
            to: "new-episode-id",
            canonicalPodcastID: Self.feedURL,
            modelContext: context
        )
        try context.save()

        #expect(record.episodeID == "new-episode-id")
        #expect(record.podcastID == Self.feedURL)
        let newRelativePath = try #require(record.localRelativePath)
        #expect(newRelativePath == "EpisodeDownloads/new-episode-id.mp3")
        #expect(FileManager.default.fileExists(atPath: fileStore.fileURL(relativePath: newRelativePath).path))
        #expect(!FileManager.default.fileExists(atPath: fileStore.fileURL(relativePath: oldRelativePath).path))
        #expect(store.record(for: "new-episode-id") === record)
        #expect(store.record(for: "old-episode-id") == nil)
    }

    @Test("A re-keyed Clever Speed download pushes out no saved download and still goes once played")
    func rekeyedPauseShorteningDownloadStaysMarked() async throws {
        let context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: "saved", audio: "https://example.com/audio/saved.mp3", title: "Saved", date: Self.dateOne),
            makeEpisode(guid: "stream", audio: "https://example.com/audio/stream.mp3", title: "Stream", date: Self.dateTwo),
        ])
        let v2 = makeSnapshot(episodes: [
            v1.episodes[0],
            makeEpisode(guid: "stream-2", audio: "https://example.com/audio/stream.mp3", title: "Stream", date: Self.dateTwo),
        ])
        let savedID = v1.episodes[0].id.rawValue
        let oldID = v1.episodes[1].id.rawValue
        let newID = v2.episodes[1].id.rawValue
        let appModel = try await makeAppModel(snapshots: [v1, v2], context: context)
        for (episodeID, completedAt) in [(savedID, Self.dateOne), (oldID, Self.dateTwo)] {
            context.insert(try makeCompletedDownload(episodeID: episodeID, completedAt: completedAt, in: appModel.downloads))
        }
        try context.save()
        await appModel.downloads.load(modelContext: context)
        #expect(appModel.downloadSettings.updatePauseShorteningDownloadMarks(
            [oldID: PauseShorteningDownloadMark(state: .made, podcastID: Self.feedURL)],
            modelContext: context
        ))

        await appModel.library.refresh(feedURL: Self.feedURL, modelContext: context)

        let relaunched = DownloadSettingsStore()
        relaunched.load(modelContext: context)
        #expect(relaunched.pauseShorteningDownloadMarks == [
            newID: PauseShorteningDownloadMark(state: .made, podcastID: Self.feedURL)
        ])
        #expect(appModel.setKeepLimitOverride(.one, forPodcastID: Self.feedURL, modelContext: context))
        #expect(Set(appModel.downloads.records.map(\.episodeID)) == [savedID, newID])

        #expect(appModel.markEpisodePlayed(EpisodeListItemSnapshot(episode: v2.episodes[1]), modelContext: context))
        #expect(appModel.downloads.records.map(\.episodeID) == [savedID])
    }

    @Test(
        "When a re-key finds two downloads, the Clever Speed mark is the surviving one's",
        arguments: [
            (oldIsMarked: true, successorState: EpisodeDownloadState.completed, survivorIsMarked: false),
            (oldIsMarked: false, successorState: .completed, survivorIsMarked: true),
            (oldIsMarked: true, successorState: .failed, survivorIsMarked: true),
            (oldIsMarked: false, successorState: .failed, survivorIsMarked: false),
        ]
    )
    func rekeyCollisionKeepsSurvivorsMark(
        oldIsMarked: Bool,
        successorState: EpisodeDownloadState,
        survivorIsMarked: Bool
    ) async throws {
        let context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
        let v1 = makeSnapshot(episodes: [
            makeEpisode(guid: "stream", audio: "https://example.com/audio/stream.mp3", title: "Stream", date: Self.dateOne)
        ])
        let v2 = makeSnapshot(episodes: [
            makeEpisode(guid: "stream-2", audio: "https://example.com/audio/stream.mp3", title: "Stream", date: Self.dateOne)
        ])
        let oldID = v1.episodes[0].id.rawValue
        let newID = v2.episodes[0].id.rawValue
        let appModel = try await makeAppModel(snapshots: [v1, v2], context: context)
        context.insert(try makeCompletedDownload(episodeID: oldID, completedAt: Self.dateOne, in: appModel.downloads))
        let successor = try makeCompletedDownload(episodeID: newID, completedAt: Self.dateTwo, in: appModel.downloads)
        successor.state = successorState
        context.insert(successor)
        try context.save()
        await appModel.downloads.load(modelContext: context)
        #expect(appModel.downloadSettings.updatePauseShorteningDownloadMarks(
            [oldIsMarked ? oldID : newID: PauseShorteningDownloadMark(state: .made, podcastID: Self.feedURL)],
            modelContext: context
        ))

        await appModel.library.refresh(feedURL: Self.feedURL, modelContext: context)

        #expect(appModel.downloads.records.map(\.episodeID) == [newID])
        #expect((appModel.downloadSettings.pauseShorteningDownloadMarks[newID] != nil) == survivorIsMarked)
        #expect(appModel.downloadSettings.pauseShorteningDownloadMarks[oldID] == nil)
    }

    @Test("Deleting a re-keyed Clever Speed partial leaves the file saved for the returned old episode")
    func deletingRekeyedPartialKeepsReturnedEpisodesFile() async throws {
        let context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
        let audio = "https://example.com/audio/stream.mp3"
        let old = makeEpisode(guid: "stream", audio: audio, title: "Stream", date: Self.dateOne)
        let new = makeEpisode(guid: "stream-2", audio: audio, title: "Stream", date: Self.dateOne)
        let oldID = old.id.rawValue
        let newID = new.id.rawValue
        let appModel = try await makeAppModel(
            snapshots: [[old], [new], [new, old]].map { makeSnapshot(episodes: $0) },
            downloader: ScriptedEpisodeAudioDownloader(contents: Data("saved audio".utf8)),
            context: context
        )
        let paused = EpisodeDownloadRecord(
            episodeID: oldID,
            podcastID: Self.feedURL,
            sourceAudioURL: audio,
            localRelativePath: "EpisodeDownloads/\(oldID).mp3",
            state: .paused,
            bytesReceived: 7
        )
        let fileURL = try #require(appModel.downloads.diagnosticsFileURL(for: paused))
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: directory.appending(path: "\(oldID).partial"))
        context.insert(paused)
        try context.save()
        await appModel.downloads.load(modelContext: context)
        #expect(appModel.downloadSettings.updatePauseShorteningDownloadMarks(
            [oldID: PauseShorteningDownloadMark(state: .made, podcastID: Self.feedURL)],
            modelContext: context
        ))

        await appModel.library.refresh(feedURL: Self.feedURL, modelContext: context)
        try #require(appModel.downloads.record(for: newID)?.state == .paused)
        await appModel.library.refresh(feedURL: Self.feedURL, modelContext: context)
        try #require(Set(appModel.library.episodes.map(\.episodeID)) == [oldID, newID])
        #expect(appModel.downloads.startDownload(for: EpisodeListItemSnapshot(episode: old), modelContext: context))
        #expect(await waitUntil { appModel.downloads.record(for: oldID)?.state == .completed })
        #expect(appModel.markEpisodePlayed(EpisodeListItemSnapshot(episode: new), modelContext: context))

        #expect(appModel.downloads.records.map(\.episodeID) == [oldID])
        #expect(appModel.downloads.record(for: oldID)?.state == .completed)
        #expect(try Data(contentsOf: fileURL) == Data("saved audio".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["\(oldID).mp3"])
    }

    @Test("A cancelled download stays cancelled when its episode is re-keyed during Clever Speed playback")
    func rekeyedCancelledPauseShorteningDownloadStaysGone() async throws {
        let context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
        // Never answers, so a stream of it stays requested instead of failing.
        let audio = "https://192.0.2.1/stream.mp3"
        let v1 = makeSnapshot(episodes: [makeEpisode(guid: "stream", audio: audio, title: "Stream", date: Self.dateOne)])
        let v2 = makeSnapshot(episodes: [makeEpisode(guid: "stream-2", audio: audio, title: "Stream", date: Self.dateOne)])
        let oldID = v1.episodes[0].id.rawValue
        let downloader = RecordingHangingEpisodeAudioDownloader()
        let appModel = try await makeAppModel(snapshots: [v1, v2], downloader: downloader, context: context)
        defer { appModel.playback.unload() }
        appModel.restorePlaybackSurfaceIfNeeded(modelContext: context)
        #expect(appModel.setPauseShorteningEnabled(true, modelContext: context))
        let episode = EpisodeListItemSnapshot(episode: v1.episodes[0])
        try appModel.playEpisode(episode, modelContext: context)
        try #require(appModel.downloads.startDownload(for: episode, modelContext: context))
        try #require(await waitUntil { downloader.requestCount == 1 })
        try #require(appModel.downloadSettings.updatePauseShorteningDownloadMarks(
            [oldID: PauseShorteningDownloadMark(state: .made, podcastID: Self.feedURL)], modelContext: context
        ))
        appModel.downloads.cancelDownload(episodeID: oldID, modelContext: context)

        await appModel.library.refresh(feedURL: Self.feedURL, modelContext: context)
        appModel.playback.pause()
        await settle()
        appModel.playback.play()
        await settle()
        try appModel.playEpisode(EpisodeListItemSnapshot(episode: v2.episodes[0]), modelContext: context)
        await settle()

        #expect(appModel.library.episode(with: oldID) == nil)
        #expect(downloader.requestCount == 1)
        #expect(appModel.downloads.records.isEmpty)
        #expect(appModel.downloadSettings.pauseShorteningDownloadMarks.isEmpty)
    }

    @Test("Transcript records and per-episode directories re-key onto the successor ID")
    func transcriptSidecarMigration() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeTranscriptFileStore(baseDirectory: temporaryDirectory)
        let store = EpisodeTranscriptionStore(fileStore: fileStore)
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)

        let oldRelativePath = fileStore.relativePath(episodeID: "old-episode-id", fingerprint: "fingerprint-1")
        let oldFileURL = fileStore.fileURL(relativePath: oldRelativePath)
        try FileManager.default.createDirectory(
            at: oldFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: oldFileURL)
        let record = EpisodeTranscriptRecord(
            episodeID: "old-episode-id",
            podcastID: "https://example.com/old-feed.xml",
            sourceAudioURL: "https://example.com/audio/file.mp3",
            state: .completed,
            transcriptRelativePath: oldRelativePath
        )
        context.insert(record)
        try context.save()

        try store.migrateEpisodeSidecars(
            from: "old-episode-id",
            to: "new-episode-id",
            canonicalPodcastID: Self.feedURL,
            modelContext: context
        )
        try context.save()

        #expect(record.episodeID == "new-episode-id")
        #expect(record.podcastID == Self.feedURL)
        let newRelativePath = try #require(record.transcriptRelativePath)
        #expect(newRelativePath == fileStore.relativePath(episodeID: "new-episode-id", fingerprint: "fingerprint-1"))
        #expect(FileManager.default.fileExists(atPath: fileStore.fileURL(relativePath: newRelativePath).path))
        #expect(!FileManager.default.fileExists(atPath: oldFileURL.path))
    }

    @Test("Ad-analysis records and per-episode directories re-key onto the successor ID")
    func adAnalysisSidecarMigration() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeAdAnalysisFileStore(baseDirectory: temporaryDirectory)
        let store = EpisodeAdAnalysisStore(fileStore: fileStore)
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)

        let oldRelativePath = fileStore.relativePath(episodeID: "old-episode-id", transcriptFingerprint: "fp-1")
        let oldFileURL = fileStore.fileURL(relativePath: oldRelativePath)
        try FileManager.default.createDirectory(
            at: oldFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: oldFileURL)
        let record = EpisodeAdAnalysisRecord(
            episodeID: "old-episode-id",
            podcastID: "https://example.com/old-feed.xml",
            state: .completed,
            analysisRelativePath: oldRelativePath
        )
        context.insert(record)
        try context.save()
        store.load(modelContext: context)

        try store.migrateEpisodeSidecars(
            from: "old-episode-id",
            to: "new-episode-id",
            canonicalPodcastID: Self.feedURL,
            modelContext: context
        )
        try context.save()

        #expect(record.episodeID == "new-episode-id")
        #expect(record.podcastID == Self.feedURL)
        let newRelativePath = try #require(record.analysisRelativePath)
        #expect(newRelativePath == fileStore.relativePath(episodeID: "new-episode-id", transcriptFingerprint: "fp-1"))
        #expect(FileManager.default.fileExists(atPath: fileStore.fileURL(relativePath: newRelativePath).path))
        #expect(!FileManager.default.fileExists(atPath: oldFileURL.path))
        #expect(store.record(for: "new-episode-id") === record)
        #expect(store.record(for: "old-episode-id") == nil)
    }

    @Test("Transcript-analysis records and per-episode directories re-key onto the successor ID")
    func transcriptAnalysisSidecarMigration() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        let fileStore = EpisodeTranscriptAnalysisFileStore(baseDirectory: temporaryDirectory)
        let store = EpisodeTranscriptAnalysisStore(fileStore: fileStore)
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)

        let oldRelativePath = fileStore.relativePath(episodeID: "old-episode-id", transcriptFingerprint: "fp-1")
        let oldFileURL = fileStore.fileURL(relativePath: oldRelativePath)
        try FileManager.default.createDirectory(
            at: oldFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: oldFileURL)
        let record = EpisodeTranscriptAnalysisRecord(
            episodeID: "old-episode-id",
            podcastID: "https://example.com/old-feed.xml",
            state: .completed,
            analysisRelativePath: oldRelativePath
        )
        context.insert(record)
        try context.save()
        store.load(modelContext: context)

        try store.migrateEpisodeSidecars(
            from: "old-episode-id",
            to: "new-episode-id",
            canonicalPodcastID: Self.feedURL,
            modelContext: context
        )
        try context.save()

        #expect(record.episodeID == "new-episode-id")
        #expect(record.podcastID == Self.feedURL)
        let newRelativePath = try #require(record.analysisRelativePath)
        #expect(newRelativePath == fileStore.relativePath(episodeID: "new-episode-id", transcriptFingerprint: "fp-1"))
        #expect(FileManager.default.fileExists(atPath: fileStore.fileURL(relativePath: newRelativePath).path))
        #expect(!FileManager.default.fileExists(atPath: oldFileURL.path))
        #expect(store.record(for: "new-episode-id") === record)
        #expect(store.record(for: "old-episode-id") == nil)
    }

    // MARK: - Helpers

    private func makeSnapshot(episodes: [Episode]) -> FeedSnapshot {
        FeedSnapshot(
            podcast: Podcast(
                id: URLCanonicalizer.podcastID(for: URL(string: Self.feedURL)!),
                feedURL: URL(string: Self.feedURL)!,
                title: "Reconciled Show"
            ),
            episodes: episodes
        )
    }

    private func makeEpisode(guid: String?, audio: String?, title: String, date: Date?) -> Episode {
        let audioURL = audio.flatMap(URL.init(string:))
        let feedURL = URL(string: Self.feedURL)!
        return Episode(
            id: EpisodeIdentity.makeID(
                feedURL: feedURL,
                guid: guid,
                audioURL: audioURL,
                title: title,
                publishedAt: date
            ),
            podcastID: URLCanonicalizer.podcastID(for: feedURL),
            podcastTitle: "Reconciled Show",
            title: title,
            publishedAt: date,
            duration: 120,
            audioURL: audioURL,
            guid: guid
        )
    }

    private func makeAppModel(
        snapshots: [FeedSnapshot],
        downloader: any EpisodeAudioDownloading = RecordingHangingEpisodeAudioDownloader(),
        context: ModelContext
    ) async throws -> OpenCastAppModel {
        let appModel = OpenCastAppModel(
            library: LibraryStore(
                feedService: SequencedStubFeedService(snapshots: [Self.feedURL: snapshots]),
                localCache: SQLiteLocalLibraryCacheStore.inMemory()
            ),
            downloads: DownloadStore(
                downloader: downloader,
                fileStore: EpisodeDownloadFileStore(baseDirectory: try makeTemporaryDirectory())
            )
        )
        try await appModel.library.subscribe(to: Self.feedURL, modelContext: context)
        return appModel
    }

    private func makeCompletedDownload(
        episodeID: String,
        completedAt: Date,
        in downloads: DownloadStore
    ) throws -> EpisodeDownloadRecord {
        let audio = Data("audio \(episodeID)".utf8)
        let record = EpisodeDownloadRecord(
            episodeID: episodeID,
            podcastID: Self.feedURL,
            sourceAudioURL: "https://example.com/audio/\(episodeID).mp3",
            localRelativePath: "EpisodeDownloads/\(episodeID).mp3",
            state: .completed,
            bytesReceived: Int64(audio.count),
            completedAt: completedAt
        )
        let fileURL = try #require(downloads.localFileURL(for: record))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try audio.write(to: fileURL)
        return record
    }

    private func settle() async {
        for _ in 0..<200 {
            await Task.yield()
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "OpenCastReconciliationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private actor SequencedStubFeedService: FeedService {
    private var snapshotsByURL: [String: [FeedSnapshot]]

    init(snapshots: [String: [FeedSnapshot]]) {
        snapshotsByURL = snapshots
    }

    func fetchFeed(at url: URL) async throws -> FeedSnapshot {
        let key = url.absoluteString
        guard var snapshots = snapshotsByURL[key], let next = snapshots.first else {
            throw SequencedStubFeedError(message: "No stub snapshot for \(key)")
        }
        if snapshots.count > 1 {
            snapshots.removeFirst()
            snapshotsByURL[key] = snapshots
        }
        return next
    }
}

private struct SequencedStubFeedError: Error, LocalizedError {
    let message: String

    var errorDescription: String? {
        message
    }
}
