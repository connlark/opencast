import Foundation
import OpenCastAnalysis
import OpenCastCore
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Playlist builder app library")
struct PlaylistBuilderAppLibraryTests {
    private static let feedURL = "https://example.com/builder-followed.xml"
    private static let unfollowedFeedURL = "https://example.com/builder-unfollowed.xml"
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Lists and show counts keep unplayed, in progress and played apart")
    func listeningStatesStayApart() async throws {
        let library = try await makeLibrary(
            episodes: [
                makeEpisode(id: "fresh"),
                makeEpisode(id: "started"),
                makeEpisode(id: "finished"),
            ],
            progress: [
                EpisodeProgressRecord(episodeID: "started", podcastID: Self.feedURL, position: 600, duration: 1_800),
                EpisodeProgressRecord(episodeID: "finished", podcastID: Self.feedURL, isPlayed: true),
            ]
        )

        let unplayed = await library.episodes(PlaylistBuilderEpisodeQuery(state: .unplayed, limit: 10))
        let inProgress = await library.episodes(PlaylistBuilderEpisodeQuery(state: .inProgress, limit: 10))
        let played = await library.episodes(PlaylistBuilderEpisodeQuery(state: .played, limit: 10))

        #expect(unplayed.rows.map(\.ref.episodeID) == ["fresh"])
        #expect(inProgress.rows.map(\.ref.episodeID) == ["started"])
        #expect(played.rows.map(\.ref.episodeID) == ["finished"])
        #expect(await library.shows().map(\.unplayedCount) == [1])
    }

    @Test("A minutes bound compares the feed's seconds and never matches an unknown length")
    func minutesBoundsCompareSeconds() async throws {
        let library = try await makeLibrary(episodes: [
            makeEpisode(id: "short", duration: 1_230),
            makeEpisode(id: "edge", duration: 1_800),
            makeEpisode(id: "unknown", duration: nil),
        ])

        let under = await library.episodes(PlaylistBuilderEpisodeQuery(maximumMinutes: 30, limit: 10))
        let over = await library.episodes(PlaylistBuilderEpisodeQuery(minimumMinutes: 30, limit: 10))

        #expect(under.rows.map(\.ref.episodeID) == ["short"])
        #expect(under.rows.map(\.durationSeconds) == [1_230])
        #expect(over.rows.map(\.ref.episodeID) == ["edge"])
    }

    @Test("An existing smart playlist reaches the model with its followed shows only, or not at all")
    func existingSmartPlaylistsDropUnfollowedShows() async throws {
        let library = try await makeLibrary(
            episodes: [makeEpisode(id: "fresh")],
            playlists: [
                PlaylistRecord(
                    name: "Kept",
                    kind: .smart,
                    ruleJSON: PlaylistRule(podcastIDs: [Self.feedURL, Self.unfollowedFeedURL], limit: 25).encodedJSON()
                ),
                PlaylistRecord(
                    name: "Gone",
                    kind: .smart,
                    ruleJSON: PlaylistRule(podcastIDs: [Self.unfollowedFeedURL], limit: 25).encodedJSON()
                ),
            ]
        )

        let playlists = await library.playlists()

        #expect(
            playlists == [
                PlaylistBuilderExistingPlaylist(
                    name: "Kept",
                    kind: .smart(
                        PlaylistBuilderSmartRule(
                            shows: [PlaylistBuilderShowRef(podcastID: Self.feedURL)],
                            state: .unplayed,
                            sort: .newest,
                            limit: 25
                        )
                    )
                )
            ]
        )
    }

    @Test("A token equal to the row's own GUID is dropped from sixteen characters up")
    func ownIdentifierDropStartsAtSixteenCharacters() async throws {
        let library = try await makeLibrary(episodes: [
            makeEpisode(id: "sixteen", guid: "ABCDEFGHIJKLMNOP", summary: "Listen (abcdefghijklmnop) now."),
            makeEpisode(id: "fifteen", guid: "ABCDEFGHIJKLMNO", summary: "Listen (abcdefghijklmno) now."),
        ])

        let rows = await library.details([
            PlaylistBuilderEpisodeRef(podcastID: Self.feedURL, episodeID: "sixteen"),
            PlaylistBuilderEpisodeRef(podcastID: Self.feedURL, episodeID: "fifteen"),
        ])

        #expect(rows.map(\.about) == ["Listen now.", "Listen (abcdefghijklmno) now."])
    }

    @Test("Titles, the author and playlist names drop a token equal to their row's own identifier")
    func ownIdentifierDropCoversEveryString() async throws {
        let library = try await makeLibrary(
            episodes: [
                makeEpisode(id: "guid-titled", title: "Recap 0123456789ABCDEF0123 extra", guid: "0123456789abcdef0123"),
                makeEpisode(id: "soft-hyphen", title: "Bonus fedcba98\u{00AD}76543210FEDC cut", guid: "fedcba9876543210fedc"),
            ],
            showTitle: "Followed Show (https://example.com/builder-followed.xml)",
            author: "HTTPS://EXAMPLE.COM/BUILDER-FOLLOWED.XML Hosts",
            playlists: [
                PlaylistRecord(
                    playlistID: "8f1c2b3a-4d5e-4f60-8172-93a4b5c6d7e8",
                    name: "Mix 8F1C2B3A-4D5E-4F60-8172-93A4B5C6D7E8"
                )
            ]
        )

        let episodes = await library.episodes(PlaylistBuilderEpisodeQuery(limit: 10))
        let shows = await library.shows()
        let playlists = await library.playlists()

        #expect(episodes.rows.map(\.title) == ["Recap extra", "Bonus cut"])
        #expect(shows.map(\.title) == ["Followed Show"])
        #expect(shows.map(\.author) == ["Hosts"])
        #expect(playlists.map(\.name) == ["Mix"])
    }

    @Test("A search row ranked past the tenth hit quotes its match from deep in the show notes")
    func searchQuotesAMatchDeepInTheNotes() async throws {
        let titled = (1...11).map { makeEpisode(id: "titled-\($0)", title: "Cryptochrome Part \($0)") }
        let deep = makeEpisode(
            id: "deep",
            title: "Night Flight",
            summary: "A night of birdsong.",
            showNotesHTML: "<p>" + String(repeating: "filler ", count: 715) + "cryptochrome guides migration.</p>"
        )
        let library = try await makeLibrary(episodes: titled + [deep])

        let page = try #require(await library.search("cryptochrome", PlaylistBuilderEpisodeQuery(limit: 20)))

        let position = try #require(page.rows.firstIndex { $0.ref.episodeID == "deep" })
        try #require(position >= 10)
        #expect(page.rows[position].about?.contains("cryptochrome guides migration.") == true)
    }

    private func makeLibrary(
        episodes: [Episode],
        showTitle: String = "Followed Show",
        author: String? = nil,
        progress: [EpisodeProgressRecord] = [],
        playlists: [PlaylistRecord] = []
    ) async throws -> PlaylistBuilderAppLibrary {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let cache = SQLiteLocalLibraryCacheStore.inMemory()
        let feedURL = try #require(URL(string: Self.feedURL))
        let podcast = Podcast(id: PodcastID(rawValue: Self.feedURL), feedURL: feedURL, title: showTitle, author: author)
        try await cache.upsertCache(from: FeedSnapshot(podcast: podcast, episodes: episodes), refreshedAt: Self.now)
        // Ready before the library loads, so its own preparation finds nothing to rebuild.
        try await cache.prepareEpisodeSearchIndex()
        context.insert(SubscriptionRecord(feedURL: Self.feedURL, title: showTitle))
        for record in progress {
            context.insert(record)
        }
        for record in playlists {
            context.insert(record)
        }
        try context.save()
        let library = LibraryStore(localCache: cache, now: { Self.now })
        try #require(await library.load(modelContext: context))
        let playlistStore = PlaylistStore(saveSyncedStore: SyncedStoreSelfSaveLedger().save)
        playlistStore.load(modelContext: context)
        return PlaylistBuilderAppLibrary(
            snapshot: PlaylistBuilderLibrarySnapshot.capture(library: library, playlists: playlistStore),
            cache: cache,
            preview: { _, _ in PlaylistBuilderRulePreview(episodes: [], total: 0) }
        )
    }

    private func makeEpisode(
        id: String,
        title: String? = nil,
        duration: TimeInterval? = 1_800,
        guid: String? = nil,
        summary: String? = nil,
        showNotesHTML: String? = nil
    ) -> Episode {
        Episode(
            id: EpisodeID(rawValue: id),
            podcastID: PodcastID(rawValue: Self.feedURL),
            podcastTitle: "Followed Show",
            title: title ?? "Episode \(id)",
            summary: summary,
            showNotesHTML: showNotesHTML,
            publishedAt: Self.now,
            duration: duration,
            audioURL: URL(string: "https://example.com/\(id).mp3"),
            guid: guid ?? id
        )
    }
}
