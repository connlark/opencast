import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import OpenCastCore
import SwiftData
import Synchronization
import Testing
@testable import OpenCast

@MainActor
@Suite("Playlist builder session")
struct PlaylistBuilderSessionTests {
    nonisolated static let googleKey = AnalysisKeyFixtures.key(AnalysisKeyFixtures.googleText)
    nonisolated static let openAIKey = AnalysisKeyFixtures.key(AnalysisKeyFixtures.openAIText)
    nonisolated static let alphaFeed = "https://example.com/alpha.xml"
    nonisolated static let betaFeed = "https://example.com/beta.xml"
    nonisolated static let privateFeed = "https://feeds.example.com/private/f3a9c27d1e8b4f60a5d2c7e9b1f4a8d3/feed.xml"

    final class SaveProbe {
        var failsSaves = false
        private(set) var count = 0

        func save(_ context: ModelContext) throws {
            count += 1
            if failsSaves {
                throw CocoaError(.fileWriteUnknown)
            }
            try context.save()
        }
    }

    nonisolated enum Interruption: CaseIterable, Sendable {
        case stop
        case close

        @MainActor
        func interrupt(_ session: PlaylistBuilderSession) {
            switch self {
            case .stop:
                session.stop()
            case .close:
                session.close()
            }
        }
    }

    nonisolated final class HeldConversationClient: AnalysisHTTPClient {
        private let inner: AnalysisUITestConversationClient
        private let arrived: AsyncTestGate
        private let released: AsyncTestGate
        private let sendsBeforeHold: Int

        init(
            _ inner: AnalysisUITestConversationClient,
            arrived: AsyncTestGate,
            released: AsyncTestGate,
            after sendsBeforeHold: Int = 0
        ) {
            self.inner = inner
            self.arrived = arrived
            self.released = released
            self.sendsBeforeHold = sendsBeforeHold
        }

        func send(
            _ request: AnalysisHTTPRequest,
            timeoutSeconds: Double,
            maximumBodyBytes: Int
        ) async throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse {
            if inner.sent.count >= sendsBeforeHold {
                await arrived.release()
                await released.wait()
            }
            return try await inner.send(request, timeoutSeconds: timeoutSeconds, maximumBodyBytes: maximumBodyBytes)
        }
    }

    /// Holds the first key read after `arm()` by blocking its thread, as `key(for:)` is synchronous.
    nonisolated final class KeyReadHold: @unchecked Sendable {
        private let state = Mutex((armed: false, holding: false))
        private let released = DispatchSemaphore(value: 0)

        var isHolding: Bool {
            state.withLock { $0.holding }
        }

        var fault: InMemoryAnalysisProviderKeyStorage.Fault {
            { [self] operation, _ in
                let holds = state.withLock { hold in
                    guard hold.armed, operation == .read else {
                        return false
                    }
                    hold = (armed: false, holding: true)
                    return true
                }
                if holds {
                    _ = released.wait(timeout: .now() + .seconds(60))
                }
                return nil
            }
        }

        func arm() {
            state.withLock { $0.armed = true }
        }

        func release() {
            released.signal()
        }
    }

    @MainActor
    final class Stack {
        let container: ModelContainer
        let context: ModelContext
        let cache: SQLiteLocalLibraryCacheStore
        let library: LibraryStore
        let playlistSaves: SaveProbe
        let playlists: PlaylistStore
        let keyStorage: CountingKeyStorage
        let keys: AnalysisProviderKeyStore
        let selection: AnalysisProviderSelectionStore
        let usage: AnalysisUsageStore
        let consentSaves: SaveProbe
        let consent: PlaylistBuilderConsentStore
        let client: AnalysisUITestConversationClient
        let session: PlaylistBuilderSession
        private let runs: AnalysisRunRecordStore
        private let suiteName: String

        init(
            keys seeded: [AnalysisProvider: AnalysisProviderKey],
            consents: [AnalysisProvider],
            script: [AnalysisHTTPResponse],
            isEnabled: Bool = true,
            keyFault: InMemoryAnalysisProviderKeyStorage.Fault? = nil,
            client wrapClient: (AnalysisUITestConversationClient) -> any AnalysisHTTPClient = { $0 }
        ) throws {
            let container = try OpenCastModelContainerFactory.make(inMemory: true)
            let context = ModelContext(container)
            let cache = SQLiteLocalLibraryCacheStore.inMemory()
            let library = LibraryStore(localCache: cache)
            let playlistSaves = SaveProbe()
            let playlists = PlaylistStore(saveSyncedStore: SyncedStoreSelfSaveLedger(performSave: playlistSaves.save).save)
            let keyStorage = CountingKeyStorage(
                InMemoryAnalysisProviderKeyStorage(seeded: seeded.mapValues { ($0, syncs: false) }, fault: keyFault)
            )
            let keys = AnalysisProviderKeyStore(storage: keyStorage)
            let selection = AnalysisProviderSelectionStore()
            let policy = AnalysisPolicySnapshotStore.fixed(.baked)
            let runs = AnalysisRunRecordStore(directory: AnalysisRunTestFixtures.temporaryDirectory())
            let usage = AnalysisUsageStore()
            let consentSaves = SaveProbe()
            let consent = PlaylistBuilderConsentStore(save: consentSaves.save)
            let client = AnalysisUITestConversationClient(script.map { .success($0) })
            let suiteName = "opencast-playlist-builder-session-tests-\(UUID().uuidString)"
            let routes = AnalysisRouteResolver(
                keys: keys,
                policy: policy,
                storedChoice: { feature in selection.storedChoice(for: feature) },
                trialStatus: AnalysisTrialStatusCache(defaults: UserDefaults(suiteName: suiteName)!, fetch: { nil }),
                trial: FixedTrialConnection(exchange: nil, isConfigured: false),
                trialReachability: AnalysisTrialReachability { false },
                runs: runs
            )
            let transports = AnalysisTransportFactory(policy: policy, runs: runs, keys: keyStorage, client: wrapClient(client))
            for provider in consents {
                consent.grant(provider, modelContext: context)
            }
            session = PlaylistBuilderSession(PlaylistBuilderSessionDependencies(
                isEnabled: isEnabled,
                library: library,
                playlists: playlists,
                policy: policy,
                keys: keys,
                selection: selection,
                routes: routes,
                transports: transports,
                usage: usage,
                consent: consent,
                downloadRecords: { [] },
                writeSummary: { _ in },
                now: { .now }
            ))
            self.container = container
            self.context = context
            self.cache = cache
            self.library = library
            self.playlistSaves = playlistSaves
            self.playlists = playlists
            self.keyStorage = keyStorage
            self.keys = keys
            self.selection = selection
            self.usage = usage
            self.consentSaves = consentSaves
            self.consent = consent
            self.client = client
            self.runs = runs
            self.suiteName = suiteName
        }

        deinit {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: runs.directory)
        }

        func seed(_ shows: [FeedSnapshot]) async throws {
            for show in shows {
                try await cache.upsertCache(from: show, refreshedAt: Date(timeIntervalSince1970: 1_795_600_000))
                context.insert(SubscriptionRecord(feedURL: show.podcast.feedURL.absoluteString, title: show.podcast.title))
            }
            try context.save()
            try #require(await library.load(modelContext: context))
            await keys.refreshPresences()
        }

        func run(_ request: String) async throws {
            session.prepare(modelContext: context)
            session.send(request, modelContext: context)
            try await settle()
        }

        func settle() async throws {
            try #require(await waitUntil { self.session.activity == .idle })
        }

        var sentText: String {
            client.sent.map { String(decoding: $0.body ?? Data(), as: UTF8.self).lowercased() }.joined(separator: "\n")
        }
    }

    static var alpha: FeedSnapshot {
        show(Self.alphaFeed, title: "Show Alpha", episodes: [
            ("alpha-1", "Alpha One", 1_795_000_000),
            ("alpha-2", "Alpha Two", 1_794_000_000),
            ("alpha-3", "Alpha Three", 1_793_000_000),
        ])
    }

    static var beta: FeedSnapshot {
        show(Self.betaFeed, title: "Show Beta", episodes: [("beta-1", "Beta One", 1_795_500_000)])
    }

    static var privateShow: FeedSnapshot {
        let podcast = Podcast(
            id: PodcastID(rawValue: privateFeed),
            feedURL: URL(string: privateFeed)!,
            title: "Show Private \(privateFeed)",
            summary: "Subscribe at \(privateFeed) or write to host@example.org.",
            websiteURL: URL(string: "https://site.example.net/show")
        )
        return FeedSnapshot(podcast: podcast, episodes: [
            Episode(
                id: EpisodeID(rawValue: "ep6c2a9e4f1b7d3a8e5c0f2b9d4a7e1c3f"),
                podcastID: podcast.id,
                podcastTitle: podcast.title,
                title: "Private Episode One",
                summary: "Listen at \(privateFeed), see https://sponsor.example.org/offer or mail host@example.org. "
                    + "urn:uuid:5b1e8f3a-9c2d-4e7f-8a6b-1d3c5e7f9a2b",
                publishedAt: Date(timeIntervalSince1970: 1_795_000_000),
                duration: 1_800,
                audioURL: URL(string: "https://media.example.com/audio/a7d4e1b9c3f2.mp3"),
                guid: "urn:uuid:5b1e8f3a-9c2d-4e7f-8a6b-1d3c5e7f9a2b"
            ),
            Episode(
                id: EpisodeID(rawValue: "ep9d1f4b7a2c8e3f6a0b5d9c2e7f1a4b"),
                podcastID: podcast.id,
                podcastTitle: podcast.title,
                title: "Private Episode Two",
                summary: "Mirror: Feeds.Example.COM/private/F3A9C27D1E8B4F60A5D2C7E9B1F4A8D3/feed.xml today.",
                publishedAt: Date(timeIntervalSince1970: 1_794_000_000),
                duration: 1_500,
                audioURL: URL(string: "https://media.example.com/audio/b2e8f4a1c6d9.mp3"),
                guid: "urn:uuid:0e4b7c2d-1f9a-4c3e-b8d6-5a2f7e9c1b3d"
            ),
        ])
    }

    static func show(_ feed: String, title: String, episodes: [(id: String, title: String, published: TimeInterval)]) -> FeedSnapshot {
        let podcast = Podcast(id: PodcastID(rawValue: feed), feedURL: URL(string: feed)!, title: title)
        return FeedSnapshot(podcast: podcast, episodes: episodes.map { episode in
            Episode(
                id: EpisodeID(rawValue: episode.id),
                podcastID: podcast.id,
                podcastTitle: title,
                title: episode.title,
                publishedAt: Date(timeIntervalSince1970: episode.published),
                duration: 1_200,
                audioURL: URL(string: "https://example.com/\(episode.id).mp3"),
                guid: episode.id
            )
        })
    }

    static func manualDraftScript() -> [AnalysisHTTPResponse] {
        [
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [("list_episodes", "{}")]),
            AnalysisUITestConversationScript.reply(
                provider: .openai,
                calls: [("propose_playlist", #"{"name":"Commute","note":"Two short ones.","episodes":["e3","e1"]}"#)]
            ),
            AnalysisUITestConversationScript.reply(provider: .openai, text: "Here it is."),
        ]
    }

    static func smartDraftScript() -> [AnalysisHTTPResponse] {
        [
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [("list_shows", "{}")]),
            AnalysisUITestConversationScript.reply(
                provider: .openai,
                calls: [(
                    "propose_smart_playlist",
                    #"{"name":"Fresh Alpha","note":"New ones.","shows":["s1"],"state":"unplayed","sort":"newest"}"#
                )]
            ),
            AnalysisUITestConversationScript.reply(provider: .openai, text: "Here it is."),
        ]
    }

    private func storedItems(in context: ModelContext) throws -> [PlaylistItemRecord] {
        try context.fetch(
            FetchDescriptor<PlaylistItemRecord>(
                sortBy: [
                    SortDescriptor(\.sortKey, comparator: .lexical),
                    SortDescriptor(\.addedAt),
                    SortDescriptor(\.itemID, comparator: .lexical)
                ]
            )
        )
    }

    @Test("The builder gets the full duration before revising a catch-up mix to just under two hours")
    func catchUpDuration() async throws {
        var alpha = Self.alpha
        alpha.episodes[0].duration = 2_399.75
        alpha.episodes[1].duration = 2_399.75
        alpha.episodes[2].duration = 2_399.5
        var beta = Self.beta
        beta.episodes[0].duration = 74
        let stack = try Stack(keys: [.openai: Self.openAIKey], consents: [.openai], script: [
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [("list_episodes", "{}")]),
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [
                ("propose_playlist", #"{"name":"Mix","note":"All four","episodes":["e1","e2","e3","e4"]}"#),
            ]),
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [
                ("propose_playlist", #"{"name":"Recap","note":"Three","episodes":["e2","e3","e4","e4","e99"]}"#),
            ]),
            AnalysisUITestConversationScript.reply(provider: .openai, text: "Here it is."),
        ])
        try await stack.seed([alpha, beta])

        try await stack.run("catch me up on what I missed this week, under two hours")

        let body = try #require(stack.client.sent.last?.body)
        let input = try #require(try JSONParser.parse(String(decoding: body, as: UTF8.self))["input"]?.arrayValue)
        let results = try input.compactMap { $0["output"]?.stringValue }.map(JSONParser.parse)
        try #require(results.count == 3)
        #expect(results[0]["rows"]?.arrayValue?.compactMap { $0["duration_seconds"] } == [
            .integer(74), .double(2_399.75), .double(2_399.75), .double(2_399.5),
        ])
        #expect(results[1]["total_seconds"] == .integer(7_273))
        guard case .number(let minutes) = results[1]["total_minutes"] else {
            Issue.record("Missing total_minutes")
            return
        }
        #expect(abs(minutes.doubleValue - 121.21666666666667) < 0.000001)
        #expect(results[1]["error"] != nil)
        #expect(results[2]["total_seconds"] == .integer(7_199))
        try #require(stack.session.drafts.count == 1)
        guard case .manual(let episodes) = stack.session.drafts.first?.content else {
            Issue.record("Expected the revised manual draft")
            return
        }
        #expect(episodes.map(\.episodeID) == ["alpha-1", "alpha-2", "alpha-3"])
    }

    @Test("An unverified replacement leaves the original draft and explains why the change failed", arguments: zip(
        [3_600, nil] as [Double?], [PlaylistBuilderDurationIssue.tooLong, .unknownLength]
    ))
    func replacementDuration(seconds: Double?, issue: PlaylistBuilderDurationIssue) async throws {
        var alpha = Self.alpha
        alpha.episodes[0].duration = 3_600
        alpha.episodes[1].duration = seconds
        let stack = try Stack(keys: [.openai: Self.openAIKey], consents: [.openai], script: [
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [("list_episodes", "{}")]),
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [
                ("propose_playlist", #"{"name":"Original","note":"One","episodes":["e1"]}"#),
            ]),
            AnalysisUITestConversationScript.reply(provider: .openai, text: "Here it is."),
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [
                ("propose_playlist", #"{"name":"Longer","note":"Two","episodes":["e1","e2"],"replaces":"d1"}"#),
            ]),
            AnalysisUITestConversationScript.reply(provider: .openai, text: "Both fit!"),
        ])
        try await stack.seed([alpha])
        try await stack.run("Catch me up on this week in under two hours")

        try await stack.run("Add the second one")

        #expect(stack.session.drafts.map(\.name) == ["Original"])
        #expect(stack.session.requests.last?.durationIssue == issue)
        #expect(stack.session.requests.last?.closingText == nil)
    }

    @Test("A manual draft saves its episodes in the proposed order in one save")
    func manualDraftSavesInOrder() async throws {
        let stack = try Stack(keys: [.openai: Self.openAIKey], consents: [.openai], script: Self.manualDraftScript())
        try await stack.seed([Self.alpha])
        try await stack.run("Two for the commute")
        let draft = try #require(stack.session.drafts.first)

        let playlistID = try #require(stack.session.save(draft.id, modelContext: stack.context))

        let storedContext = ModelContext(stack.container)
        let record = try #require(try storedContext.fetch(FetchDescriptor<PlaylistRecord>()).first)
        #expect(stack.playlistSaves.count == 1)
        #expect(record.playlistID == playlistID)
        #expect(record.kind == .manual)
        #expect(record.origin == .ai)
        #expect(try storedItems(in: storedContext).map(\.episodeID) == ["alpha-3", "alpha-1"])
        #expect(stack.playlists.itemsByPlaylistID[playlistID]?.map(\.episodeID) == ["alpha-3", "alpha-1"])
    }

    @Test("A failed save leaves no playlist, item or tombstone and keeps the draft")
    func failedSaveLeavesNothing() async throws {
        let stack = try Stack(keys: [.openai: Self.openAIKey], consents: [.openai], script: Self.manualDraftScript())
        try await stack.seed([Self.alpha])
        try await stack.run("Two for the commute")
        let draft = try #require(stack.session.drafts.first)
        stack.playlistSaves.failsSaves = true

        let playlistID = stack.session.save(draft.id, modelContext: stack.context)

        let storedContext = ModelContext(stack.container)
        #expect(playlistID == nil)
        #expect(stack.session.saveErrorMessage != nil)
        #expect(stack.session.drafts.map(\.id) == [draft.id])
        #expect(stack.playlists.playlists.isEmpty)
        #expect(try storedContext.fetchCount(FetchDescriptor<PlaylistRecord>()) == 0)
        #expect(try storedContext.fetchCount(FetchDescriptor<PlaylistItemRecord>()) == 0)
        #expect(try storedContext.fetchCount(FetchDescriptor<PlaylistTombstoneRecord>()) == 0)
        #expect(try stack.context.fetchCount(FetchDescriptor<PlaylistRecord>()) == 0)
    }

    @Test("A smart draft saves a version 1 rule naming the chosen show")
    func smartDraftSavesRule() async throws {
        let stack = try Stack(keys: [.openai: Self.openAIKey], consents: [.openai], script: Self.smartDraftScript())
        try await stack.seed([Self.alpha, Self.beta])
        try await stack.run("New episodes of the first show")
        let draft = try #require(stack.session.drafts.first)

        let playlistID = try #require(stack.session.save(draft.id, modelContext: stack.context))

        let record = try #require(try ModelContext(stack.container).fetch(FetchDescriptor<PlaylistRecord>()).first)
        #expect(record.playlistID == playlistID)
        #expect(record.kind == .smart)
        #expect(record.origin == .ai)
        #expect(
            PlaylistRule.decode(record.ruleJSON)
                == PlaylistRule(podcastIDs: [Self.alphaFeed], status: .unplayed, sortOrder: .newestFirst)
        )
    }

    @Test("A smart draft whose shows are no longer followed does not save")
    func smartDraftWithoutShowsDoesNotSave() async throws {
        let stack = try Stack(keys: [.openai: Self.openAIKey], consents: [.openai], script: Self.smartDraftScript())
        try await stack.seed([Self.alpha, Self.beta])
        try await stack.run("New episodes of the first show")
        let draft = try #require(stack.session.drafts.first)
        await stack.library.unsubscribe(feedURL: Self.alphaFeed, modelContext: stack.context)
        try #require(stack.library.uniqueSubscriptions.map(\.feedURL) == [Self.betaFeed])

        let playlistID = stack.session.save(draft.id, modelContext: stack.context)

        #expect(!stack.session.canSave(draft.id))
        #expect(playlistID == nil)
        #expect(try ModelContext(stack.container).fetchCount(FetchDescriptor<PlaylistRecord>()) == 0)
    }

    @Test(
        "A smart draft that lost a named or priority show is shown again before it saves",
        arguments: zip(
            [
                #"{"name":"Both","note":"Both shows.","shows":["s1","s2"],"state":"unplayed","sort":"newest"}"#,
                #"{"name":"Beta First","note":"Beta leads.","priority_shows":["s2"],"state":"unplayed","sort":"newest"}"#,
            ],
            [
                PlaylistRule(podcastIDs: [PlaylistBuilderSessionTests.alphaFeed], status: .unplayed, sortOrder: .newestFirst),
                PlaylistRule(status: .unplayed, sortOrder: .newestFirst),
            ]
        )
    )
    func smartDraftNarrowedBeforeSave(proposal: String, saved: PlaylistRule) async throws {
        let stack = try Stack(keys: [.openai: Self.openAIKey], consents: [.openai], script: [
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [("list_shows", "{}")]),
            AnalysisUITestConversationScript.reply(provider: .openai, calls: [("propose_smart_playlist", proposal)]),
            AnalysisUITestConversationScript.reply(provider: .openai, text: "Here it is."),
        ])
        try await stack.seed([Self.alpha, Self.beta])
        try await stack.run("Something new")
        let draft = try #require(stack.session.drafts.first)
        await stack.library.unsubscribe(feedURL: Self.betaFeed, modelContext: stack.context)

        let firstSave = stack.session.save(draft.id, modelContext: stack.context)

        let shown = try #require(stack.session.drafts.first)
        let shownRule: PlaylistRule? = if case .smart(let rule, _, _) = shown.content { rule } else { nil }
        #expect(firstSave == nil)
        #expect(stack.session.saveErrorMessage == nil)
        #expect(shown.lostUnfollowedShows)
        #expect(shownRule == saved)
        #expect(try ModelContext(stack.container).fetchCount(FetchDescriptor<PlaylistRecord>()) == 0)

        let playlistID = try #require(stack.session.save(draft.id, modelContext: stack.context))

        let record = try #require(try ModelContext(stack.container).fetch(FetchDescriptor<PlaylistRecord>()).first)
        #expect(record.playlistID == playlistID)
        #expect(PlaylistRule.decode(record.ruleJSON) == saved)
    }

    @Test("A Save while a later request is held writes no playlist and does not end the conversation")
    func saveWhileRequestHeldWritesNothing() async throws {
        let arrived = AsyncTestGate()
        let released = AsyncTestGate()
        let stack = try Stack(
            keys: [.openai: Self.openAIKey],
            consents: [.openai],
            script: Self.manualDraftScript() + [AnalysisUITestConversationScript.reply(provider: .openai, text: "Nothing more.")],
            client: { HeldConversationClient($0, arrived: arrived, released: released, after: 3) }
        )
        try await stack.seed([Self.alpha])
        try await stack.run("Two for the commute")
        let draft = try #require(stack.session.drafts.first)
        stack.session.send("One more", modelContext: stack.context)
        await arrived.wait()

        let playlistID = stack.session.save(draft.id, modelContext: stack.context)
        await released.release()
        try await stack.settle()

        #expect(playlistID == nil)
        #expect(try ModelContext(stack.container).fetchCount(FetchDescriptor<PlaylistRecord>()) == 0)
        #expect(stack.session.endOfConversation == nil)
        #expect(stack.session.requests.map(\.madeDraft) == [true, false])
    }

    @Test(
        "No request body carries a feed, audio or website address, a GUID, an episode id, a link or an email",
        arguments: [AnalysisProvider.google, .openai]
    )
    func requestBodiesCarryNoIdentifiers(provider: AnalysisProvider) async throws {
        let probe: [AnalysisHTTPResponse] = provider == .google ? [AnalysisUITestConversationScript.tierProbeAccepted] : []
        let stack = try Stack(
            keys: [provider: provider == .google ? Self.googleKey : Self.openAIKey],
            consents: [provider],
            script: probe + [
                AnalysisUITestConversationScript.reply(provider: provider, calls: [("list_shows", "{}"), ("list_playlists", "{}")]),
                AnalysisUITestConversationScript.reply(provider: provider, calls: [("list_episodes", #"{"detail":"snippets"}"#)]),
                AnalysisUITestConversationScript.reply(provider: provider, calls: [("get_episodes", #"{"ids":["e1","e2"]}"#)]),
                AnalysisUITestConversationScript.reply(provider: provider, text: "Nothing fits."),
            ]
        )
        try await stack.seed([Self.privateShow])
        stack.playlists.create(name: "Saved from \(Self.privateFeed)", kind: .manual, modelContext: stack.context)

        try await stack.run("Something for the commute")

        try #require(stack.session.ending == .noProposal)
        let sent = stack.sentText
        #expect(sent.contains("show private"))
        #expect(sent.contains("private episode two"))
        let leaked = [
            "f3a9c27d1e8b4f60a5d2c7e9b1f4a8d3",
            "feeds.example.com",
            "media.example.com",
            "site.example.net",
            "sponsor.example.org",
            "host@example.org",
            "5b1e8f3a-9c2d-4e7f-8a6b-1d3c5e7f9a2b",
            "0e4b7c2d-1f9a-4c3e-b8d6-5a2f7e9c1b3d",
            "ep6c2a9e4f1b7d3a8e5c0f2b9d4a7e1c3f",
            "ep9d1f4b7a2c8e3f6a0b5d9c2e7f1a4b",
        ].filter { sent.contains($0) }
        #expect(leaked == [])
    }

    @Test("Without a key nothing is sent")
    func noKeySendsNothing() async throws {
        let stack = try Stack(keys: [:], consents: [.google, .openai], script: [])
        try await stack.seed([Self.alpha])

        try await stack.run("Something new")

        #expect(stack.session.ending == .keyRequired(.noKey))
        #expect(stack.client.sent.isEmpty)
    }

    @Test("Without consent nothing is sent, not even the tier check")
    func noConsentSendsNothing() async throws {
        let stack = try Stack(
            keys: [.google: Self.googleKey],
            consents: [],
            script: [AnalysisUITestConversationScript.tierProbeAccepted]
        )
        try await stack.seed([Self.alpha])

        try await stack.run("Something new")

        #expect(stack.session.ending == .consentRequired)
        #expect(stack.client.sent.isEmpty)
    }

    @Test("Consent withdrawn while the tier check waits to start stops the check")
    func consentWithdrawnBeforeTierCheckSendsNothing() async throws {
        let stack = try Stack(
            keys: [.google: Self.googleKey],
            consents: [.google],
            script: [AnalysisUITestConversationScript.tierProbeAccepted]
        )
        try await stack.seed([Self.alpha])
        stack.session.prepare(modelContext: stack.context)
        stack.session.send("Something new", modelContext: stack.context)

        stack.consent.withdraw(.google, modelContext: stack.context)
        try await stack.settle()

        #expect(stack.session.ending == .consentRequired)
        #expect(stack.client.sent.isEmpty)
    }

    @Test("Consent stays withdrawn when its row cannot be deleted")
    func failedWithdrawalStaysWithdrawn() async throws {
        let stack = try Stack(
            keys: [.google: Self.googleKey],
            consents: [.google],
            script: [AnalysisUITestConversationScript.tierProbeAccepted]
        )
        try await stack.seed([Self.alpha])
        stack.consentSaves.failsSaves = true

        let removed = stack.consent.withdraw(.google, modelContext: stack.context)
        try await stack.run("Something new")

        #expect(!removed)
        #expect(stack.session.ending == .consentRequired)
        #expect(stack.client.sent.isEmpty)
    }

    @Test("A prepare while the tier check waits changes nothing, and the run goes to the provider first shown")
    func prepareDuringTierCheckIsIgnored() async throws {
        let stack = try Stack(
            keys: [.google: Self.googleKey, .openai: Self.openAIKey],
            consents: [.google, .openai],
            script: [
                AnalysisUITestConversationScript.tierProbeAccepted,
                AnalysisUITestConversationScript.reply(provider: .google, text: "Nothing fits."),
            ]
        )
        try await stack.seed([Self.alpha])
        let openAI = try #require(AnalysisPolicySnapshot.baked.modelEntry(for: .playlistBuilder, provider: .openai))
        stack.session.prepare(modelContext: stack.context)
        try #require(stack.session.provider == .google)
        stack.session.send("Something new", modelContext: stack.context)

        stack.selection.select(openAI.identity, for: .playlistBuilder, modelContext: stack.context)
        stack.session.prepare(modelContext: stack.context)
        try await stack.settle()

        #expect(stack.session.provider == .google)
        #expect(stack.session.ending == .noProposal)
        #expect(
            stack.client.sent.map { $0.url.host() }
                == ["generativelanguage.googleapis.com", "generativelanguage.googleapis.com"]
        )
    }

    @Test("Delete Data ends an open session: consent in memory is cleared, its drafts go and Save writes nothing")
    func dataNukeEndsOpenSession() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let cache = SQLiteLocalLibraryCacheStore.inMemory()
        let root = FileManager.default.temporaryDirectory
            .appending(path: "PlaylistBuilderSessionTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = AnalysisUITestConversationClient(Self.manualDraftScript().map { .success($0) })
        let appModel = OpenCastAppModel(
            appAttestSuspension: AppAttestSuspension(),
            cacheController: OpenCastCacheController(rootDirectory: root.appending(path: "Caches", directoryHint: .isDirectory)),
            library: LibraryStore(localCache: cache),
            downloads: DownloadStore(
                fileStore: EpisodeDownloadFileStore(baseDirectory: root.appending(path: "ApplicationSupport", directoryHint: .isDirectory))
            ),
            analysisPolicy: .fixed(.baked),
            analysisKeys: AnalysisProviderKeyStore(
                storage: InMemoryAnalysisProviderKeyStorage(seeded: [.openai: (Self.openAIKey, syncs: false)])
            ),
            analysisTransportFixture: AnalysisUITestTransportMode(answer: .fixture, holds: false, conversationClient: client),
            syncStatus: SyncStatusStore(accountStatusProvider: AvailableCloudKitAccountStatusProvider()),
            allowsAutomaticFeedRefresh: false,
            isPlaylistBuilderEnabled: true
        )
        try await cache.upsertCache(from: Self.alpha, refreshedAt: Date(timeIntervalSince1970: 1_795_600_000))
        context.insert(SubscriptionRecord(feedURL: Self.alphaFeed, title: "Show Alpha"))
        try context.save()
        try #require(await appModel.library.load(modelContext: context))
        await appModel.analysisKeys.refreshPresences()
        let session = appModel.makePlaylistBuilderSession()
        appModel.playlistBuilderConsent.grant(.openai, modelContext: context)
        session.prepare(modelContext: context)
        session.send("Two for the commute", modelContext: context)
        try #require(await waitUntil { session.activity == .idle })
        let draft = try #require(session.drafts.first)
        let sentBefore = client.sent.count

        try await appModel.nukeAllData(modelContext: context)
        session.send("One more", modelContext: context)

        #expect(!appModel.playlistBuilderConsent.isGranted(.openai))
        #expect(session.drafts.isEmpty)
        #expect(session.save(draft.id, modelContext: context) == nil)
        #expect(try context.fetchCount(FetchDescriptor<PlaylistRecord>()) == 0)
        #expect(client.sent.count == sentBefore)
    }

    @Test("An inconclusive tier check ends the request with only the check sent")
    func inconclusiveTierCheckSendsNoLibrary() async throws {
        let overloaded = #"{"error":{"code":503,"message":"The model is overloaded.","status":"UNAVAILABLE"}}"#
        let stack = try Stack(
            keys: [.google: Self.googleKey],
            consents: [.google],
            script: [AnalysisHTTPResponse(status: 503, contentType: "application/json", body: Data(overloaded.utf8))]
        )
        try await stack.seed([Self.alpha])

        try await stack.run("Something new")

        #expect(stack.session.ending == .keyCheckInconclusive)
        #expect(stack.client.sent.count == 1)
    }

    @Test(
        "A free-tier answer from Google ends the session, and nothing more is sent after it",
        arguments: zip(
            [
                [AnalysisUITestConversationScript.tierProbeFreeTier],
                [AnalysisUITestConversationScript.tierProbeAccepted, AnalysisUITestConversationScript.tierProbeFreeTier],
            ],
            [1, 2]
        )
    )
    func freeTierAnswerEndsTheSession(script: [AnalysisHTTPResponse], sends: Int) async throws {
        let stack = try Stack(keys: [.google: Self.googleKey], consents: [.google], script: script)
        try await stack.seed([Self.alpha])
        try await stack.run("Something new")

        stack.session.send("Something else", modelContext: stack.context)
        try await stack.settle()

        #expect(stack.session.ending == .freeTierKey)
        #expect(!stack.session.canContinue)
        #expect(stack.client.sent.count == sends)
    }

    @Test("A run with a failed send counts its billed tokens once")
    func failedSendCountedOnce() async throws {
        let outputLimit = #"{"candidates":[{"content":{"role":"model","parts":[{"text":"Here"}]},"finishReason":"MAX_TOKENS"}],"#
            + #""usageMetadata":{"promptTokenCount":300,"candidatesTokenCount":30,"totalTokenCount":330}}"#
        let stack = try Stack(
            keys: [.google: Self.googleKey],
            consents: [.google],
            script: [
                AnalysisUITestConversationScript.tierProbeAccepted,
                AnalysisUITestConversationScript.reply(provider: .google, calls: [("list_shows", "{}")], inputTokens: 100, outputTokens: 10),
                AnalysisHTTPResponse(status: 200, contentType: "application/json", body: Data(outputLimit.utf8)),
            ]
        )
        try await stack.seed([Self.alpha])

        try await stack.run("Something new")

        try #require(stack.session.ending == .failed(.outputLimit))
        let usage = stack.usage.usage(for: .google)
        #expect(usage.monthInputTokens == 400)
        #expect(usage.monthOutputTokens == 40)
    }

    @Test("With the builder off, a session reads no key or stored choice and sends nothing")
    func flagOffReadsAndSendsNothing() async throws {
        let stack = try Stack(
            keys: [.google: Self.googleKey],
            consents: [.google],
            script: [AnalysisUITestConversationScript.tierProbeAccepted],
            isEnabled: false
        )
        try await stack.seed([Self.alpha])
        stack.context.insert(LocalPreferenceRecord(key: "aiServices.provider.playlistBuilder", value: "google"))
        try stack.context.save()

        try await stack.run("Something new")

        #expect(stack.session.ending == .unavailable)
        #expect(stack.keyStorage.reads == 0)
        #expect(stack.selection.storedChoice(for: .playlistBuilder) == nil)
        #expect(stack.client.sent.isEmpty)
    }

    @Test(
        "Stopped or closed while a reply that calls a tool is held, the session sends no second request",
        arguments: Interruption.allCases
    )
    func interruptedDuringReplySendsNoMore(interruption: Interruption) async throws {
        let arrived = AsyncTestGate()
        let released = AsyncTestGate()
        let stack = try Stack(
            keys: [.openai: Self.openAIKey],
            consents: [.openai],
            script: [AnalysisUITestConversationScript.reply(provider: .openai, calls: [("list_shows", "{}")])],
            client: { HeldConversationClient($0, arrived: arrived, released: released) }
        )
        try await stack.seed([Self.alpha])
        stack.session.prepare(modelContext: stack.context)
        stack.session.send("Something new", modelContext: stack.context)
        await arrived.wait()

        interruption.interrupt(stack.session)
        await released.release()
        try await stack.settle()

        #expect(stack.client.sent.count == 1)
    }

    @Test("Consent withdrawn while a reply that calls a tool is held, the request ends Consent Required with no second request sent")
    func consentWithdrawnDuringReplySendsNoMore() async throws {
        let arrived = AsyncTestGate()
        let released = AsyncTestGate()
        let stack = try Stack(
            keys: [.openai: Self.openAIKey],
            consents: [.openai],
            script: [AnalysisUITestConversationScript.reply(provider: .openai, calls: [("list_shows", "{}")])],
            client: { HeldConversationClient($0, arrived: arrived, released: released) }
        )
        try await stack.seed([Self.alpha])
        stack.session.prepare(modelContext: stack.context)
        stack.session.send("Something new", modelContext: stack.context)
        await arrived.wait()

        stack.consent.withdraw(.openai, modelContext: stack.context)
        await released.release()
        try await stack.settle()

        #expect(stack.client.sent.count == 1)
        #expect(stack.session.ending == .consentRequired)
    }

    @Test(
        "Stopped or closed while a send waits for its key read, the session lets nothing reach the client",
        arguments: Interruption.allCases
    )
    func interruptedBeforeDispatchSendsNothing(interruption: Interruption) async throws {
        let hold = KeyReadHold()
        let stack = try Stack(
            keys: [.openai: Self.openAIKey],
            consents: [.openai],
            script: [AnalysisUITestConversationScript.reply(provider: .openai, text: "Nothing fits.")],
            keyFault: hold.fault
        )
        try await stack.seed([Self.alpha])
        stack.session.prepare(modelContext: stack.context)
        stack.session.send("Something new", modelContext: stack.context)
        hold.arm()
        try #require(await waitUntil { hold.isHolding })

        interruption.interrupt(stack.session)
        hold.release()
        try await stack.settle()

        #expect(stack.client.sent.isEmpty)
    }

    @Test("With the session's input budget spent, a send reaches no client")
    func spentBudgetSendsNothing() async throws {
        let stack = try Stack(
            keys: [.openai: Self.openAIKey],
            consents: [.openai],
            script: [AnalysisUITestConversationScript.reply(provider: .openai, text: "Nothing fits.", inputTokens: 520_000)]
        )
        try await stack.seed([Self.alpha])
        try await stack.run("Something new")

        stack.session.send("Something else", modelContext: stack.context)
        try await stack.settle()

        #expect(stack.session.endOfConversation == .budgetSpent)
        #expect(stack.session.requests.count == 1)
        #expect(stack.client.sent.count == 1)
    }

    @Test("After the key changed under a request, a send reaches no client though the same key is saved again")
    func changedKeySendsNothingAfterTheSameKeyReturns() async throws {
        let stack = try Stack(
            keys: [.openai: Self.openAIKey],
            consents: [.openai],
            script: [AnalysisUITestConversationScript.reply(provider: .openai, text: "Nothing fits.")]
        )
        try await stack.seed([Self.alpha])
        stack.session.prepare(modelContext: stack.context)
        stack.session.send("Something new", modelContext: stack.context)
        try stack.keys.remove(provider: .openai, includingSyncedCopy: true)
        try await stack.settle()
        try #require(stack.session.endOfConversation == .keyChanged)
        try stack.keys.save(Self.openAIKey, provider: .openai, syncs: false)

        stack.session.send("Something else", modelContext: stack.context)
        try await stack.settle()

        #expect(stack.client.sent.isEmpty)
    }
}
