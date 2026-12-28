import Foundation
import OpenCastCore
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Moved-feed migration")
struct FeedMigrationTests {
    static let oldFeedURL = "https://example.com/old.xml"
    static let newFeedURL = "https://example.net/new.xml"
    static let dateOne = Date(timeIntervalSince1970: 1_700_000_100)

    @Test(
        "A moved feed keeps its download settings without overriding a scan opt-out at either address",
        arguments: [
            (false, nil, nil, nil, nil),
            (true, false, nil, 1_700_000_100, nil),
            (true, true, false, 1_700_000_100, nil),
            (true, true, nil, 1_700_000_100, 1_700_000_100),
            (true, nil, true, 1_700_000_100, nil),
        ] as [(Bool, Bool?, Bool?, TimeInterval?, TimeInterval?)]
    )
    func migrationPreservesDownloadChoices(
        downloads: Bool, scans: Bool?, targetScans: Bool?, expectedWatermark: TimeInterval?, expectedScanStart: TimeInterval?
    ) async throws {
        let context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
        let snapshot = makeSnapshot(feedURL: Self.newFeedURL, title: "Moving Show")
        let service = OutcomeStubFeedService(outcomes: [Self.newFeedURL: [FeedFetchOutcome(snapshot: snapshot)]])
        let library = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        let model = OpenCastAppModel(library: library, allowsAutomaticFeedRefresh: false)
        let settings = model.downloadSettings
        context.insert(SubscriptionRecord(feedURL: Self.oldFeedURL, title: "Moving Show"))
        if targetScans != nil {
            context.insert(SubscriptionRecord(feedURL: Self.newFeedURL, title: "Target", subscribedAt: Self.dateOne))
        }
        try context.save()
        await library.load(modelContext: context)
        try #require(settings.setDefaultKeepLimit(.three, modelContext: context))
        try #require(settings.setDefaultDetectAds(since: Self.dateOne, modelContext: context))
        try #require(settings.setKeepLimitOverride(.two, forPodcastID: Self.oldFeedURL, modelContext: context))
        try #require(settings.setAutoDownloadsNewEpisodes(
            downloads, forPodcastID: Self.oldFeedURL, watermark: Self.dateOne, modelContext: context
        ))
        try #require(settings.setDetectsAdsInNewEpisodes(scans, forPodcastID: Self.oldFeedURL, modelContext: context))
        try #require(model.setDetectsAdsInNewEpisodes(targetScans, forPodcastID: Self.newFeedURL, modelContext: context))
        if targetScans == true {
            try #require(model.setAutoDownloadsNewEpisodes(nil, forPodcastID: Self.newFeedURL, modelContext: context))
            try #require(model.setDefaultAutoDownloadsNewEpisodes(false, modelContext: context))
        }

        try await library.migrateSubscription(from: Self.oldFeedURL, toFeedURL: snapshot.podcast.feedURL, modelContext: context)

        #expect(settings.autoDownloadOverride(forPodcastID: Self.newFeedURL) == downloads)
        #expect(settings.detectAdsAfter(forPodcastID: Self.newFeedURL)?.timeIntervalSince1970 == expectedScanStart)
        settings.load(modelContext: context)
        #expect(settings.autoDownloadOverride(forPodcastID: Self.oldFeedURL) == nil)
        #expect(settings.autoDownloadOverride(forPodcastID: Self.newFeedURL) == downloads)
        #expect(settings.autoDownloadWatermark(forPodcastID: Self.newFeedURL)?.timeIntervalSince1970 == expectedWatermark)
        #expect(settings.detectAdsAfter(forPodcastID: Self.newFeedURL)?.timeIntervalSince1970 == expectedScanStart)
        #expect(settings.resolvedKeepLimit(forPodcastID: Self.newFeedURL) == .two)
    }

    @Test("A show keeps its manual Library position when its feed moves")
    func migrationPreservesManualOrder() async throws {
        let context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
        let moved = makeSnapshot(feedURL: Self.newFeedURL, title: "Moving Show")
        let service = OutcomeStubFeedService(outcomes: [Self.newFeedURL: [FeedFetchOutcome(snapshot: moved)]])
        let library = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        let model = OpenCastAppModel(library: library, allowsAutomaticFeedRefresh: false)
        context.insert(SubscriptionRecord(feedURL: Self.oldFeedURL, title: "Moving Show"))
        context.insert(SubscriptionRecord(feedURL: "https://example.com/a", title: "A"))
        try context.save()
        let settings = model.libraryDisplaySettings
        try #require(settings.setManualOrder([Self.oldFeedURL], modelContext: context))

        try await library.migrateSubscription(from: Self.oldFeedURL, toFeedURL: moved.podcast.feedURL, modelContext: context)

        #expect(settings.orderedSubscriptions(in: library).first?.feedURL == Self.newFeedURL)
        settings.load(modelContext: context)
        #expect(settings.orderedSubscriptions(in: library).first?.feedURL == Self.newFeedURL)
    }

    @Test("A declared itunes:new-feed-url migrates the subscription and carries progress")
    func newFeedURLDeclarationMigratesSubscription() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let oldSnapshotV1 = makeSnapshot(feedURL: Self.oldFeedURL, title: "Moving Show")
        var oldSnapshotV2 = oldSnapshotV1
        oldSnapshotV2.newFeedURL = URL(string: Self.newFeedURL)
        let newSnapshot = makeSnapshot(feedURL: Self.newFeedURL, title: "Moving Show")
        let service = OutcomeStubFeedService(outcomes: [
            Self.oldFeedURL: [
                FeedFetchOutcome(snapshot: oldSnapshotV1),
                FeedFetchOutcome(snapshot: oldSnapshotV2, newFeedURL: URL(string: Self.newFeedURL))
            ],
            Self.newFeedURL: [FeedFetchOutcome(snapshot: newSnapshot)]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        try await store.subscribe(to: Self.oldFeedURL, modelContext: context)

        let oldEpisodeID = oldSnapshotV1.episodes[0].id.rawValue
        let newEpisodeID = newSnapshot.episodes[0].id.rawValue
        #expect(oldEpisodeID != newEpisodeID)
        context.insert(
            EpisodeProgressRecord(episodeID: oldEpisodeID, podcastID: Self.oldFeedURL, position: 240)
        )
        try context.save()

        await store.refresh(feedURL: Self.oldFeedURL, modelContext: context)

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        #expect(subscriptions.map(\.feedURL) == [Self.newFeedURL])

        let progress = try context.fetch(FetchDescriptor<EpisodeProgressRecord>())
        #expect(progress.map(\.episodeID) == [newEpisodeID])
        #expect(progress.first?.podcastID == Self.newFeedURL)

        let tombstones = try context.fetch(FetchDescriptor<SyncTombstoneRecord>())
        #expect(
            tombstones.contains { tombstone in
                tombstone.scope == SyncTombstoneScope.subscription.rawValue
                    && tombstone.feedURL == Self.oldFeedURL
            }
        )
        #expect(
            tombstones.contains { tombstone in
                tombstone.scope == SyncTombstoneScope.episodeProgress.rawValue
                    && tombstone.episodeID == oldEpisodeID
            }
        )

        #expect(Set(store.episodes.map(\.podcastID)) == Set([Self.newFeedURL]))
    }

    @Test("A migration collision keeps the largest valid intro and outro trims")
    func migrationCollisionMergesPlaybackSkips() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let newSnapshot = makeSnapshot(feedURL: Self.newFeedURL, title: "Moving Show")
        let service = OutcomeStubFeedService(outcomes: [
            Self.newFeedURL: [FeedFetchOutcome(snapshot: newSnapshot)]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        context.insert(
            SubscriptionRecord(
                feedURL: Self.oldFeedURL,
                title: "Moving Show",
                skipIntroSeconds: 45,
                skipOutroSeconds: 10
            )
        )
        context.insert(
            SubscriptionRecord(
                feedURL: Self.newFeedURL,
                title: "Moving Show",
                skipIntroSeconds: 30,
                skipOutroSeconds: 20
            )
        )
        try context.save()
        await store.load(modelContext: context)

        try await store.migrateSubscription(
            from: Self.oldFeedURL,
            toFeedURL: try #require(URL(string: Self.newFeedURL)),
            modelContext: context
        )

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        let subscription = try #require(subscriptions.first)
        #expect(subscriptions.count == 1)
        #expect(subscription.feedURL == Self.newFeedURL)
        #expect(subscription.skipIntroSeconds == 45)
        #expect(subscription.skipOutroSeconds == 20)
        #expect(store.podcastPlaybackSkipSettings(forPodcastID: Self.newFeedURL) == PodcastPlaybackSkipSettings(
            skipIntroSeconds: 45,
            skipOutroSeconds: 20
        ))
    }

    @Test("A migration carries the show's own speed to the new feed URL")
    func migrationCarriesPlaybackRate() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let newSnapshot = makeSnapshot(feedURL: Self.newFeedURL, title: "Moving Show")
        let service = OutcomeStubFeedService(outcomes: [
            Self.newFeedURL: [FeedFetchOutcome(snapshot: newSnapshot)]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        context.insert(SubscriptionRecord(feedURL: Self.oldFeedURL, title: "Moving Show", playbackRate: 1.5))
        try context.save()
        await store.load(modelContext: context)

        try await store.migrateSubscription(
            from: Self.oldFeedURL,
            toFeedURL: try #require(URL(string: Self.newFeedURL)),
            modelContext: context
        )

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        #expect(subscriptions.map(\.feedURL) == [Self.newFeedURL])
        #expect(subscriptions.first?.playbackRate == 1.5)
        #expect(store.podcastPlaybackRateOverride(forPodcastID: Self.newFeedURL) == 1.5)
    }

    @Test(
        "A migration collision keeps the new record's own speed, else takes the old one",
        arguments: [
            (oldRate: 1.5, newRate: 2.0, expectedRate: 2.0),
            (oldRate: 1.5, newRate: 0.0, expectedRate: 1.5),
            (oldRate: 0.0, newRate: 1.25, expectedRate: 1.25)
        ]
    )
    func migrationCollisionMergesPlaybackRate(oldRate: Double, newRate: Double, expectedRate: Double) async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let newSnapshot = makeSnapshot(feedURL: Self.newFeedURL, title: "Moving Show")
        let service = OutcomeStubFeedService(outcomes: [
            Self.newFeedURL: [FeedFetchOutcome(snapshot: newSnapshot)]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        context.insert(SubscriptionRecord(feedURL: Self.oldFeedURL, title: "Moving Show", playbackRate: oldRate))
        context.insert(SubscriptionRecord(feedURL: Self.newFeedURL, title: "Moving Show", playbackRate: newRate))
        try context.save()
        await store.load(modelContext: context)

        try await store.migrateSubscription(
            from: Self.oldFeedURL,
            toFeedURL: try #require(URL(string: Self.newFeedURL)),
            modelContext: context
        )

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        #expect(subscriptions.map(\.feedURL) == [Self.newFeedURL])
        #expect(subscriptions.first?.playbackRate == expectedRate)
        #expect(store.podcastPlaybackRateOverride(forPodcastID: Self.newFeedURL) == Float(expectedRate))
    }

    @Test(
        "A migration carries the show's Clever Speed, and a value without a speed beside it counts on neither side",
        arguments: [
            ((1.5, 2), nil, 2),
            ((0, 2), nil, 0),
            ((1.5, 2), (0, 0), 2),
            ((1.5, 1), (0, 2), 1),
            ((1.5, 0), (0, 2), 0),
            ((1.5, 2), (2, 1), 1),
            ((0, 2), (2, 0), 0)
        ] as [((playbackRate: Double, stored: Int), (playbackRate: Double, stored: Int)?, Int)]
    )
    func migrationCarriesPauseShortening(
        old: (playbackRate: Double, stored: Int),
        new: (playbackRate: Double, stored: Int)?,
        expected: Int
    ) async throws {
        let context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
        let service = OutcomeStubFeedService(outcomes: [
            Self.newFeedURL: [FeedFetchOutcome(snapshot: makeSnapshot(feedURL: Self.newFeedURL, title: "Moving Show"))]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        for (feedURL, show) in [(Self.oldFeedURL, old), (Self.newFeedURL, new)] {
            if let show {
                context.insert(SubscriptionRecord(
                    feedURL: feedURL,
                    title: "Moving Show",
                    playbackRate: show.playbackRate,
                    pauseShortening: show.stored
                ))
            }
        }
        try context.save()
        await store.load(modelContext: context)

        try await store.migrateSubscription(
            from: Self.oldFeedURL,
            toFeedURL: try #require(URL(string: Self.newFeedURL)),
            modelContext: context
        )

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        #expect(subscriptions.map(\.feedURL) == [Self.newFeedURL])
        #expect(subscriptions.map(\.pauseShortening) == [expected])
    }

    @Test("A migration carries the show's Add to Up Next position to the new feed URL")
    func migrationCarriesUpNextAutoAdd() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let newSnapshot = makeSnapshot(feedURL: Self.newFeedURL, title: "Moving Show")
        let service = OutcomeStubFeedService(outcomes: [
            Self.newFeedURL: [FeedFetchOutcome(snapshot: newSnapshot)]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        context.insert(SubscriptionRecord(feedURL: Self.oldFeedURL, title: "Moving Show", autoAddToUpNext: 2))
        try context.save()
        await store.load(modelContext: context)

        try await store.migrateSubscription(
            from: Self.oldFeedURL,
            toFeedURL: try #require(URL(string: Self.newFeedURL)),
            modelContext: context
        )

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        #expect(subscriptions.map(\.feedURL) == [Self.newFeedURL])
        #expect(subscriptions.first?.autoAddToUpNext == 2)
        #expect(store.podcastUpNextAutoAddPosition(forPodcastID: Self.newFeedURL) == .top)
        #expect(store.upNextAutoAddPodcastIDs == [Self.newFeedURL])
    }

    @Test(
        "A migration collision keeps the new record's own Add to Up Next position, else takes the old one",
        arguments: [
            (oldValue: 2, newValue: 1, expectedValue: 1),
            (oldValue: 2, newValue: 0, expectedValue: 2),
            (oldValue: 0, newValue: 1, expectedValue: 1),
            (oldValue: 1, newValue: 7, expectedValue: 1)
        ]
    )
    func migrationCollisionMergesUpNextAutoAdd(oldValue: Int, newValue: Int, expectedValue: Int) async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let newSnapshot = makeSnapshot(feedURL: Self.newFeedURL, title: "Moving Show")
        let service = OutcomeStubFeedService(outcomes: [
            Self.newFeedURL: [FeedFetchOutcome(snapshot: newSnapshot)]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        context.insert(SubscriptionRecord(feedURL: Self.oldFeedURL, title: "Moving Show", autoAddToUpNext: oldValue))
        context.insert(SubscriptionRecord(feedURL: Self.newFeedURL, title: "Moving Show", autoAddToUpNext: newValue))
        try context.save()
        await store.load(modelContext: context)

        try await store.migrateSubscription(
            from: Self.oldFeedURL,
            toFeedURL: try #require(URL(string: Self.newFeedURL)),
            modelContext: context
        )

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        #expect(subscriptions.map(\.feedURL) == [Self.newFeedURL])
        #expect(subscriptions.first?.autoAddToUpNext == expectedValue)
        #expect(store.podcastUpNextAutoAddPosition(forPodcastID: Self.newFeedURL) == UpNextAutoAddPosition(stored: expectedValue))
    }

    @Test("Persistent redirect divergence suggests but never auto-migrates")
    func redirectDivergenceSuggestsWithoutMigrating() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let snapshot = makeSnapshot(feedURL: Self.oldFeedURL, title: "Redirected Show")
        let divergedURL = URL(string: "https://cdn.example.org/old.xml")!
        let service = OutcomeStubFeedService(outcomes: [
            Self.oldFeedURL: [
                FeedFetchOutcome(snapshot: snapshot),
                FeedFetchOutcome(snapshot: snapshot, finalURL: divergedURL),
                FeedFetchOutcome(snapshot: snapshot, finalURL: divergedURL),
                FeedFetchOutcome(snapshot: snapshot, finalURL: divergedURL)
            ]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        try await store.subscribe(to: Self.oldFeedURL, modelContext: context)

        await store.refresh(feedURL: Self.oldFeedURL, modelContext: context)
        await store.refresh(feedURL: Self.oldFeedURL, modelContext: context)
        #expect(store.suggestedFeedMigrationURLsByFeedURL[Self.oldFeedURL] == nil)

        await store.refresh(feedURL: Self.oldFeedURL, modelContext: context)
        #expect(store.suggestedFeedMigrationURLsByFeedURL[Self.oldFeedURL] == divergedURL)

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        #expect(subscriptions.map(\.feedURL) == [Self.oldFeedURL])
        #expect(try context.fetch(FetchDescriptor<SyncTombstoneRecord>()).isEmpty)
    }

    @Test("An http feed upgrades onto its https twin when the twin matches")
    func httpFeedUpgradesOntoMatchingHTTPSTwin() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let httpFeedURL = "http://example.com/insecure.xml"
        let httpsFeedURL = "https://example.com/insecure.xml"
        let httpSnapshot = makeSnapshot(feedURL: httpFeedURL, title: "Insecure Show")
        let httpsSnapshot = makeSnapshot(feedURL: httpsFeedURL, title: "Insecure Show")
        let service = OutcomeStubFeedService(outcomes: [
            httpFeedURL: [FeedFetchOutcome(snapshot: httpSnapshot)],
            httpsFeedURL: [FeedFetchOutcome(snapshot: httpsSnapshot)]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        try await store.subscribe(to: httpFeedURL, modelContext: context)
        context.insert(
            EpisodeProgressRecord(
                episodeID: httpSnapshot.episodes[0].id.rawValue,
                podcastID: httpFeedURL,
                position: 90
            )
        )
        try context.save()

        await store.refresh(feedURL: httpFeedURL, modelContext: context)

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        #expect(subscriptions.map(\.feedURL) == [httpsFeedURL])
        let progress = try context.fetch(FetchDescriptor<EpisodeProgressRecord>())
        #expect(progress.map(\.episodeID) == [httpsSnapshot.episodes[0].id.rawValue])
    }

    @Test("A not-modified outcome records success and leaves the cache untouched")
    func notModifiedOutcomeRecordsSuccessAndLeavesCacheUntouched() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let snapshot = makeSnapshot(feedURL: Self.oldFeedURL, title: "Unchanged Show")
        let refreshedValidators = FeedValidators(entityTag: "\"tag-2\"", bodyHash: "hash-2")
        let service = OutcomeStubFeedService(outcomes: [
            Self.oldFeedURL: [
                FeedFetchOutcome(snapshot: snapshot),
                FeedFetchOutcome(snapshot: nil, validators: refreshedValidators)
            ]
        ])
        let cache = SQLiteLocalLibraryCacheStore.inMemory()
        let store = LibraryStore(feedService: service, localCache: cache)
        try await store.subscribe(to: Self.oldFeedURL, modelContext: context)
        let cachedAtAfterSubscribe = store.episodes.first?.cachedAt

        await store.refresh(feedURL: Self.oldFeedURL, modelContext: context)

        #expect(store.latestRefreshLogByFeedURL[Self.oldFeedURL]?.errorMessage == nil)
        #expect(store.latestRefreshLogByFeedURL[Self.oldFeedURL] != nil)
        #expect(store.episodes.count == 1)
        #expect(store.episodes.first?.cachedAt == cachedAtAfterSubscribe)
        #expect(try await cache.feedValidators(forPodcastID: Self.oldFeedURL) == refreshedValidators)
    }

    @Test("An http feed with no matching https twin stays put")
    func httpFeedWithMismatchedTwinStaysPut() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let httpFeedURL = "http://example.com/insecure.xml"
        let httpsFeedURL = "https://example.com/insecure.xml"
        let httpSnapshot = makeSnapshot(feedURL: httpFeedURL, title: "Insecure Show")
        let unrelatedSnapshot = makeSnapshot(
            feedURL: httpsFeedURL,
            title: "A Different Show",
            guid: "unrelated-guid",
            audioPath: "unrelated.mp3",
            episodeTitle: "Unrelated"
        )
        let service = OutcomeStubFeedService(outcomes: [
            httpFeedURL: [FeedFetchOutcome(snapshot: httpSnapshot)],
            httpsFeedURL: [FeedFetchOutcome(snapshot: unrelatedSnapshot)]
        ])
        let store = LibraryStore(feedService: service, localCache: SQLiteLocalLibraryCacheStore.inMemory())
        try await store.subscribe(to: httpFeedURL, modelContext: context)

        await store.refresh(feedURL: httpFeedURL, modelContext: context)

        let subscriptions = try context.fetch(FetchDescriptor<SubscriptionRecord>())
        #expect(subscriptions.map(\.feedURL) == [httpFeedURL])
        #expect(try context.fetch(FetchDescriptor<SyncTombstoneRecord>()).isEmpty)
    }

    // MARK: - Helpers

    private func makeSnapshot(
        feedURL: String,
        title: String,
        guid: String = "shared-guid",
        audioPath: String = "episode.mp3",
        episodeTitle: String = "Episode One"
    ) -> FeedSnapshot {
        let url = URL(string: feedURL)!
        let audioURL = URL(string: "https://audio.example.com/\(audioPath)")!
        return FeedSnapshot(
            podcast: Podcast(
                id: URLCanonicalizer.podcastID(for: url),
                feedURL: url,
                title: title
            ),
            episodes: [
                Episode(
                    id: EpisodeIdentity.makeID(
                        feedURL: url,
                        guid: guid,
                        audioURL: audioURL,
                        title: episodeTitle,
                        publishedAt: Self.dateOne
                    ),
                    podcastID: URLCanonicalizer.podcastID(for: url),
                    podcastTitle: title,
                    title: episodeTitle,
                    publishedAt: Self.dateOne,
                    duration: 120,
                    audioURL: audioURL,
                    guid: guid
                )
            ]
        )
    }
}

private actor OutcomeStubFeedService: FeedService {
    private var outcomesByURL: [String: [FeedFetchOutcome]]

    init(outcomes: [String: [FeedFetchOutcome]]) {
        outcomesByURL = outcomes
    }

    func fetchFeed(at url: URL) async throws -> FeedSnapshot {
        guard let snapshot = try await fetchFeedOutcome(at: url, validators: nil).snapshot else {
            throw OpenCastCoreError.invalidHTTPResponse
        }
        return snapshot
    }

    func fetchFeedOutcome(at url: URL, validators: FeedValidators?) async throws -> FeedFetchOutcome {
        let key = url.absoluteString
        guard var outcomes = outcomesByURL[key], let next = outcomes.first else {
            throw OutcomeStubFeedError(message: "No stub outcome for \(key)")
        }
        if outcomes.count > 1 {
            outcomes.removeFirst()
            outcomesByURL[key] = outcomes
        }
        return next
    }
}

private struct OutcomeStubFeedError: Error, LocalizedError {
    let message: String

    var errorDescription: String? {
        message
    }
}
