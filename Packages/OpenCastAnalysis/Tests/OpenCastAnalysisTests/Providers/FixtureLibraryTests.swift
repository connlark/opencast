import Foundation
@testable import OpenCastAnalysis
@testable import OpenCastAnalysisReplay
import SQLite3
import Testing

@Suite("Fixture library")
struct FixtureLibraryTests {
    typealias Query = PlaylistBuilderEpisodeQuery<Int>

    /// The invented four-show library, built into a file of its own for each test.
    static func library() throws -> FixtureLibrary {
        let sql = try String(
            contentsOf: TestSupport.packageRoot.appending(path: "Tests/OpenCastAnalysisTests/Fixtures/playlist-builder/synthetic-library.sql"),
            encoding: .utf8
        )
        let path = FileManager.default.temporaryDirectory.appending(path: "fixture-library-\(UUID().uuidString).sqlite").path(percentEncoded: false)
        var database: OpaquePointer?
        try #require(sqlite3_open(path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
        return try FixtureLibrary(path: path, referenceDay: nil, includesCategories: true)
    }

    static func day(_ iso: String) -> PlaylistBuilderDay? {
        PlaylistBuilderDay(iso: iso)
    }

    @Test("Search needs every word, takes a word as a prefix and ignores accents")
    func search() async throws {
        let library = try Self.library()

        let volcano = try #require(await library.search("volcano", Query(limit: 10)))
        let both = try #require(await library.search("volcano reyes", Query(limit: 10)))
        let cafe = try #require(await library.search("cafe", Query(limit: 10)))

        #expect(Set(volcano.rows.map(\.ref)) == [5, 8, 13])
        #expect(volcano.rows.last?.ref == 13)
        #expect(Set(both.rows.map(\.ref)) == [5, 8])
        #expect(cafe.rows.map(\.about) == ["Recorded at the Café Orrery. Chapters: tidal heating, lava lakes, sulfur plumes."])
    }

    @Test("An episode of unknown length matches no minutes bound, and a date range takes its first day and leaves its last")
    func filters() async throws {
        let library = try Self.library()

        let underAnHour = await library.episodes(Query(shows: [4], maximumMinutes: 60, limit: 10))
        let twoDays = await library.episodes(Query(publishedAfter: Self.day("2026-11-17"), publishedBefore: Self.day("2026-11-19"), limit: 10))
        let longestStarted = await library.episodes(Query(state: .inProgress, sort: .longest, limit: 1))

        #expect(underAnHour.rows.map(\.ref) == [16, 17, 19])
        #expect(twoDays.rows.map(\.ref) == [12, 1, 13])
        #expect(longestStarted.rows.map(\.ref) == [7])
        #expect(longestStarted.total == 2)
    }

    @Test("A smart rule's preview puts priority shows first, keeps to its age, length and limit, and counts an episode in progress as unplayed")
    func preview() async throws {
        let library = try Self.library()
        let rule = PlaylistBuilderSmartRule(shows: [2, 3], priorityShows: [3], state: .unplayed, maximumAgeDays: 30, sort: .newest, limit: 10)
        guard case .smart(let stored) = try #require(await library.playlists().last).kind else {
            Issue.record("the second playlist is not a smart one")
            return
        }

        let ranked = await library.preview(rule, limit: 10)
        let shortAndNew = await library.preview(stored, limit: 10)

        #expect(ranked.rows.map(\.ref) == [10, 11, 14, 5, 6, 7])
        #expect(shortAndNew.rows.map(\.ref) == [10, 11, 14])
        #expect(shortAndNew.total == 3)
    }
}
