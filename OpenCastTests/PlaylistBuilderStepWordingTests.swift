import OpenCastAnalysis
import Testing
@testable import OpenCast

@Suite("Playlist builder step words")
struct PlaylistBuilderStepWordingTests {
    @Test(
        "A step's line counts what it found and names the days it asked for",
        arguments: zip(
            [
                PlaylistBuilderStep(
                    id: 0,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listEpisodes)),
                    state: .finished(rows: 0, total: 0)
                ),
                PlaylistBuilderStep(
                    id: 1,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listShows)),
                    state: .finished(rows: 1, total: nil)
                ),
                PlaylistBuilderStep(
                    id: 2,
                    kind: .tool(PlaylistBuilderStepCall(
                        tool: .listEpisodes,
                        showTitles: ["Northfield Morning", "Main Street Ledger"],
                        state: .unplayed,
                        publishedAfter: PlaylistBuilderDay(iso: "2026-11-22")
                    )),
                    state: .finished(rows: 28, total: 50)
                ),
                PlaylistBuilderStep(
                    id: 3,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listShows, isLaterPage: true)),
                    state: .finished(rows: 50, total: nil)
                ),
                PlaylistBuilderStep(
                    id: 4,
                    kind: .tool(PlaylistBuilderStepCall(tool: .searchEpisodes, search: "volcano")),
                    state: .finished(rows: 10, total: 13)
                ),
                PlaylistBuilderStep(
                    id: 5,
                    kind: .tool(PlaylistBuilderStepCall(tool: .searchEpisodes, search: "")),
                    state: .finished(rows: 3, total: nil)
                ),
                PlaylistBuilderStep(
                    id: 6,
                    kind: .tool(PlaylistBuilderStepCall(tool: .proposePlaylist)),
                    state: .finished(rows: 7, total: nil)
                ),
                PlaylistBuilderStep(
                    id: 7,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listEpisodes, publishedAfter: PlaylistBuilderDay(iso: "2026-11-27"))),
                    state: .finished(rows: 4, total: 4)
                ),
                PlaylistBuilderStep(
                    id: 8,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listEpisodes, publishedAfter: PlaylistBuilderDay(iso: "2026-11-26"))),
                    state: .finished(rows: 4, total: 4)
                ),
                PlaylistBuilderStep(
                    id: 9,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listEpisodes, publishedAfter: PlaylistBuilderDay(iso: "2026-11-25"))),
                    state: .finished(rows: 4, total: 4)
                ),
                PlaylistBuilderStep(
                    id: 10,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listEpisodes, publishedAfter: PlaylistBuilderDay(iso: "2026-10-27"))),
                    state: .finished(rows: 4, total: 4)
                ),
                PlaylistBuilderStep(
                    id: 11,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listEpisodes, publishedAfter: PlaylistBuilderDay(iso: "2026-10-26"))),
                    state: .finished(rows: 4, total: 4)
                ),
                PlaylistBuilderStep(
                    id: 12,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listEpisodes, publishedAfter: PlaylistBuilderDay(iso: "2026-11-28"))),
                    state: .finished(rows: 4, total: 4)
                ),
                PlaylistBuilderStep(
                    id: 13,
                    kind: .tool(PlaylistBuilderStepCall(
                        tool: .listEpisodes,
                        publishedAfter: PlaylistBuilderDay(iso: "2025-12-20"),
                        publishedBefore: PlaylistBuilderDay(iso: "2026-01-05")
                    )),
                    state: .finished(rows: 4, total: 4)
                ),
                PlaylistBuilderStep(
                    id: 14,
                    kind: .tool(PlaylistBuilderStepCall(tool: .listEpisodes, publishedBefore: PlaylistBuilderDay(iso: "2026-11-09"))),
                    state: .finished(rows: 4, total: 4)
                ),
            ],
            [
                "Listed no episodes",
                "Read your 1 show",
                "Listed 28 episodes: unplayed, in 2 shows, from the last 5 days",
                "Read 50 more shows",
                "Found 13 episodes for “volcano”",
                "Found 3 episodes",
                "Drafting…",
                "Listed 4 episodes: from today",
                "Listed 4 episodes: since yesterday",
                "Listed 4 episodes: from the last 2 days",
                "Listed 4 episodes: from the last 31 days",
                "Listed 4 episodes: since Oct 26",
                "Listed 4 episodes: since Nov 28",
                "Listed 4 episodes: Dec 20, 2025 to Jan 4",
                "Listed 4 episodes: before Nov 9",
            ]
        )
    )
    func line(step: PlaylistBuilderStep, expected: String) {
        let today = PlaylistBuilderDay(year: 2026, month: 11, day: 27)

        #expect(PlaylistBuilderStepWording.line(for: step, today: today) == expected)
    }
}
