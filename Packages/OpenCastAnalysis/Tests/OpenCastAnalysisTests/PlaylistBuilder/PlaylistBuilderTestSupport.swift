import Foundation
@testable import OpenCastAnalysis
import Synchronization

final class ScriptedConversationTransport: ConversationTransport {
    enum Step: Sendable {
        case reply([ConversationModelItem], input: UInt64 = 100)
        case fail(ConversationFailure)
    }

    private let state: Mutex<(steps: [Step], requests: [ConversationTurnRequest])>

    init(_ steps: [Step]) {
        state = Mutex((steps, []))
    }

    var requests: [ConversationTurnRequest] { state.withLock { $0.requests } }

    func send(_ request: ConversationTurnRequest) async throws(ConversationTurnError) -> ConversationTurnReply {
        let step: Step? = state.withLock { state in
            state.requests.append(request)
            return state.steps.isEmpty ? nil : state.steps.removeFirst()
        }
        switch step {
        case .reply(let items, let input)?:
            return ConversationTurnReply(items: items, usage: ConversationUsage(input: input, cached: 0, write: 0, output: 10, reasoning: 0))
        case .fail(let failure)?:
            throw ConversationTurnError(failure)
        case nil:
            throw ConversationTurnError(.requestRejected)
        }
    }
}

final class FakePlaylistLibrary: PlaylistBuilderLibrary {
    typealias Show = PlaylistBuilderShow<String>
    typealias Episode = PlaylistBuilderEpisode<String, String>

    let showRows: [Show]
    let episodeRows: [Episode]
    let onShows: @Sendable () async -> Void
    private let searched = Mutex(0)

    init(
        shows: [Show] = [FakePlaylistLibrary.show("feed-a", "Morning Brief"), FakePlaylistLibrary.show("feed-b", "Deep Field")],
        episodes: [Episode] = [
            FakePlaylistLibrary.episode("ep-1", show: "feed-a", title: "Harbor Lights", durationSeconds: 1_800),
            FakePlaylistLibrary.episode("ep-2", show: "feed-a", title: "Tide Tables", durationSeconds: 2_700),
            FakePlaylistLibrary.episode("ep-3", show: "feed-b", title: "Night Sky", durationSeconds: nil),
        ],
        onShows: @escaping @Sendable () async -> Void = {}
    ) {
        showRows = shows
        episodeRows = episodes
        self.onShows = onShows
    }

    static func show(_ ref: String, _ title: String, about: String = "A show.") -> Show {
        Show(ref: ref, title: title, author: nil, categories: [], language: "en", episodeCount: 2, unplayedCount: 1, newest: nil, about: about)
    }

    static func episode(_ ref: String, show: String, title: String, durationSeconds: Double?) -> Episode {
        Episode(ref: ref, show: show, title: title, day: PlaylistBuilderDay(year: 2026, month: 11, day: 18), durationSeconds: durationSeconds, state: .unplayed, about: nil)
    }

    var searchCount: Int { searched.withLock { $0 } }

    func shows() async -> [Show] {
        await onShows()
        return showRows
    }

    func episodes(_ query: PlaylistBuilderEpisodeQuery<String>) async -> PlaylistBuilderEpisodePage<String, String> {
        PlaylistBuilderEpisodePage(rows: Array(episodeRows.dropFirst(query.offset).prefix(query.limit)), total: episodeRows.count)
    }

    func search(_ text: String, _ query: PlaylistBuilderEpisodeQuery<String>) async -> PlaylistBuilderEpisodePage<String, String>? {
        searched.withLock { $0 += 1 }
        return PlaylistBuilderEpisodePage(rows: Array(episodeRows.prefix(query.limit)), total: episodeRows.count)
    }

    func details(_ episodes: [String]) async -> [Episode] {
        episodeRows.filter { episodes.contains($0.ref) }
    }

    func playlists() async -> [PlaylistBuilderExistingPlaylist<String>] {
        []
    }

    func preview(_ rule: PlaylistBuilderSmartRule<String>, limit: Int) async -> PlaylistBuilderEpisodePage<String, String> {
        PlaylistBuilderEpisodePage(rows: [], total: 0)
    }
}

enum PlaylistBuilderTestSupport {
    typealias Engine = PlaylistBuilderRunEngine<FakePlaylistLibrary>

    static let limits: [String: Int] = [
        "max_turns": 16, "max_tool_calls": 24, "max_request_chars": 500, "max_drafts": 4,
        "list_shows_about_chars": 200, "list_shows_page_rows": 100, "list_shows_max_result_chars": 24000, "list_episodes_default_rows": 50,
        "list_episodes_max_rows": 100, "search_episodes_default_rows": 25, "search_episodes_max_rows": 50,
        "snippet_chars": 200, "get_episodes_max_ids": 10, "get_episodes_about_chars": 700,
        "propose_playlist_max_episodes": 200, "smart_preview_rows": 10, "list_playlists_page_rows": 50,
        "max_result_chars": 24000, "max_output_tokens": 8192, "per_call_timeout_seconds": 120,
        "max_session_input_tokens": 400_000,
    ]

    static func limitsJSON(_ overrides: [String: Int] = [:]) -> JSONValue {
        .object(limits.merging(overrides) { $1 }.sorted { $0.key < $1.key }.map { JSONMember($0.key, .integer($0.value)) })
    }

    static func policy(_ overrides: [String: Int] = [:]) throws -> PlaylistBuilderPolicy {
        try PlaylistBuilderPolicy(
            instruction: "Build playlists. Today is {{today}} ({{weekday}}).",
            tools: .array(PlaylistBuilderTool.allCases.map { tool in
                .object(["name": .string(tool.rawValue), "description": .string("A tool."), "parameters": .object(["type": .string("object")])])
            }),
            limits: limitsJSON(overrides)
        )
    }

    static func engine(
        _ transport: any ConversationTransport,
        library: FakePlaylistLibrary = FakePlaylistLibrary(),
        limits: [String: Int] = [:],
        clock: any AnalysisClock = AnalysisFrozenClock()
    ) throws -> Engine {
        Engine(
            policy: try policy(limits),
            modelID: "gpt-6.1-sol",
            thinking: "medium",
            today: PlaylistBuilderDay(year: 2026, month: 11, day: 20)!,
            transport: transport,
            library: library,
            clock: clock
        )
    }

    static func call(_ name: String, _ arguments: KeyValuePairs<String, JSONValue> = [:]) -> ConversationModelItem {
        ConversationModelItem(
            .toolCall(ConversationToolCall(id: "call", name: name, arguments: .object(arguments))),
            verbatim: ConversationProviderItem(.null)
        )
    }

    static func text(_ text: String) -> ConversationModelItem {
        ConversationModelItem(.text(text), verbatim: ConversationProviderItem(.null))
    }

    static func finish(_ engine: Engine, _ request: String) async -> Engine.Result? {
        var result: Engine.Result?
        for await event in await engine.run(request) {
            if case .finished(let finished) = event { result = finished }
        }
        return result
    }

    /// What the model was sent for its calls, in order.
    static func toolResults(_ request: ConversationTurnRequest) -> [JSONValue] {
        request.items.compactMap { if case .toolResult(let result) = $0 { result.output } else { nil } }
    }

    static let limitReached = JSONValue.object(["stop": .string("Limit reached. Propose now with what you have.")])
}
