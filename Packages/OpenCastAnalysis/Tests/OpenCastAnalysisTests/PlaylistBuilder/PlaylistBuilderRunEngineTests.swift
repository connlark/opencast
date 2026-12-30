@testable import OpenCastAnalysis
@testable import OpenCastAnalysisProviders
import Testing

@Suite("Playlist builder engine")
struct PlaylistBuilderRunEngineTests {
    typealias Support = PlaylistBuilderTestSupport
    typealias Draft = PlaylistBuilderDraft<String, String>

    // MARK: Caps

    @Test("No send goes past the turn cap, the stop result goes out one turn before it, and the last turn can still propose")
    func turnCap() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_episodes")]),
            .reply([Support.call("list_episodes", ["sort": .string("oldest")])]),
            .reply([Support.call("propose_playlist", [
                "name": .string("Mix"), "episodes": .array([.string("e1"), .string("e2")]), "note": .string("Two."),
            ])]),
            .reply([Support.text("One more.")]),
        ])
        let engine = try Support.engine(transport, limits: ["max_turns": 3])

        let result = await Support.finish(engine, "a mix")

        #expect(transport.requests.count == 3)
        #expect(Support.toolResults(transport.requests[2]).last == Support.limitReached)
        #expect(result?.outcome == .proposed)
        #expect(result?.limit == .turns)
        #expect(result?.drafts == [Draft(handle: "d1", name: "Mix", note: "Two.", content: .manual(["ep-1", "ep-2"]))])
    }

    @Test("No send follows once the session's reported input reaches its cap")
    func tokenCap() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_episodes")], input: 600),
            .reply([Support.call("list_shows")], input: 700),
            .reply([Support.text("One more.")]),
        ])
        let engine = try Support.engine(transport, limits: ["max_session_input_tokens": 1000])

        let result = await Support.finish(engine, "a mix")

        #expect(transport.requests.count == 2)
        #expect(Support.toolResults(transport.requests[1]) == [Support.limitReached])
        #expect(result?.outcome == .capReached)
        #expect(result?.limit == .tokens)
    }

    @Test("Read calls past the tool-call cap get the stop result")
    func toolCallCap() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_shows"), Support.call("list_episodes")]),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport, limits: ["max_tool_calls": 1])

        let result = await Support.finish(engine, "a mix")

        #expect(Support.toolResults(transport.requests[1]).last == Support.limitReached)
        #expect(result?.limit == .toolCalls)
        #expect(result?.progress.toolCalls == 1)
    }

    @Test("The same call twice running gets the stop result instead of running again")
    func repeatGuard() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("search_episodes", ["query": .string("volcano")])]),
            .reply([Support.call("search_episodes", ["query": .string("volcano")])]),
            .reply([Support.text("Nothing more.")]),
        ])
        let library = FakePlaylistLibrary()
        let engine = try Support.engine(transport, library: library)

        _ = await Support.finish(engine, "volcano episodes")

        #expect(Support.toolResults(transport.requests[2]).last
            == .object(["stop": .string("This repeats your last call. Use the result you already have, or propose.")]))
        #expect(library.searchCount == 1)
    }

    // MARK: Stopping

    @Test("A run the caller cancels while a tool runs sends nothing further")
    func cancellation() async throws {
        let transport = ScriptedConversationTransport([.reply([Support.call("list_shows")]), .reply([Support.text("Done.")])])
        let (gate, opened) = AsyncStream.makeStream(of: Void.self)
        let engine = try Support.engine(transport, library: FakePlaylistLibrary(onShows: { for await _ in gate {} }))
        var outcome: PlaylistBuilderOutcome?

        for await event in await engine.run("a mix") {
            switch event {
            case .toolStarted:
                await engine.cancel()
                opened.finish()
            case .finished(let result):
                outcome = result.outcome
            default:
                break
            }
        }

        #expect(outcome == .stopped)
        #expect(transport.requests.count == 1)
    }

    @Test("A run started by a caller that was already cancelled sends nothing")
    func cancelledCaller() async throws {
        let transport = ScriptedConversationTransport([.reply([Support.text("Done.")])])
        let engine = try Support.engine(transport)

        let events = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await engine.run("a mix")
        }.value
        var outcomes: [PlaylistBuilderOutcome] = []
        for await case .finished(let result) in events { outcomes.append(result.outcome) }

        #expect(outcomes == [.stopped])
        #expect(transport.requests.isEmpty)
    }

    @Test("An overloaded provider gets one more send of the same turn, counted as a send")
    func transientResend() async throws {
        let transport = ScriptedConversationTransport([.fail(.overloaded), .reply([Support.text("Done.")])])
        let clock = ManualClock()
        let engine = try Support.engine(transport, clock: clock)

        async let finished = Support.finish(engine, "a mix")
        await clock.waitForSleepers()
        clock.advance(by: 2)
        let result = await finished

        #expect(transport.requests.map(\.sendIndex) == [0, 1])
        #expect(result?.outcome == .noProposal)
        #expect(result?.progress.sends == 2)
    }

    // MARK: What the model is sent

    @Test("A tool result carries no link and no email address, and the instruction carries the day")
    func scrubbedResult() async throws {
        let transport = ScriptedConversationTransport([.reply([Support.call("list_shows")]), .reply([Support.text("Done.")])])
        let library = FakePlaylistLibrary(shows: [FakePlaylistLibrary.show(
            "feed-a",
            "Morning Brief https://feeds.example.com/u/abc123?token=s3cret",
            about: "Daily news. Listen at https://feeds.example.com/u/abc123?token=s3cret or write to host@example.com today."
        )])
        let engine = try Support.engine(transport, library: library)

        _ = await Support.finish(engine, "news")

        #expect(Support.toolResults(transport.requests[1]).map(JSONWriter.string) == [
            #"{"rows":[{"id":"s1","title":"Morning Brief","language":"en","episodes":2,"unplayed":1,"about":"Daily news. Listen at or write to today."}]}"#,
        ])
        #expect(transport.requests[0].instruction == "Build playlists. Today is 2026-11-20 (Friday).")
    }

    @Test("A result says so when it applied a smaller limit than the model asked for")
    func clampedLimit() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("search_episodes", ["query": .string("volcano"), "limit": .integer(100)])]),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport, limits: ["search_episodes_default_rows": 1, "search_episodes_max_rows": 1])

        _ = await Support.finish(engine, "volcano episodes")

        let output = Support.toolResults(transport.requests[1]).first
        #expect(output?["limit"] == .integer(1))
        #expect(output?["rows"]?.arrayValue?.count == 1)
    }

    @Test("An unknown tool name gets an error result")
    func unknownTool() async throws {
        let transport = ScriptedConversationTransport([.reply([Support.call("delete_playlist")]), .reply([Support.text("Done.")])])
        let engine = try Support.engine(transport)

        let result = await Support.finish(engine, "a mix")

        #expect(Support.toolResults(transport.requests[1]) == [.object(["error": .string("Unknown tool. Use only the tools you were given.")])])
        #expect(result?.outcome == .noProposal)
    }

    // MARK: Drafts

    @Test("A total time limit applies to the whole draft even on the final turn", arguments: [
        ("A mix under 75 minutes", false),
        ("A mix of at most 1h 15m", true),
        ("A mix of at most 74 minutes", false),
        ("Unplayed episodes from my news shows under 60 minutes", true),
        ("Add something under 50 minutes", true),
        ("Add more but keep it under an hour", false),
        ("Play these episodes in under one hour", false),
        ("Under an hour and forty-five minutes", true),
        ("No shorter than one hour", true),
        ("Two episodes, each under an hour", true),
        ("Seventy-five minutes max", true),
        ("Seventy-four minutes max", false),
        ("Up to as many as fit", true),
        ("A one-hour road trip mix", true),
    ])
    func totalTimeLimit(request: String, accepted: Bool) async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_episodes")]),
            .reply([Support.call("list_shows")]),
            .reply([Support.call("propose_playlist", [
                "name": .string("Mix"), "episodes": .array([.string("e1"), .string("e2")]), "note": .string("Two."),
            ])]),
        ])
        let engine = try Support.engine(transport, limits: ["max_turns": 3])

        let result = try #require(await Support.finish(engine, request))

        #expect(result.drafts.isEmpty == !accepted)
        #expect(result.limit == .turns)
    }

    @Test("A time limit follows its own draft until the listener changes the target")
    func extendMix() async throws {
        let proposal = Support.call("propose_playlist", [
            "name": .string("Mix"), "episodes": .array([.string("e1"), .string("e2")]), "note": .string("Two."), "replaces": .string("d1"),
        ])
        let engine = try Support.engine(ScriptedConversationTransport([
            .reply([Support.call("list_episodes")]),
            .reply([Support.call("propose_playlist", [
                "name": .string("Mix"), "episodes": .array([.string("e1")]), "note": .string("One."),
            ])]),
            .reply([Support.text("Done.")]),
            .reply([Support.call("propose_smart_playlist", [
                "name": .string("News"), "state": .string("unplayed"), "sort": .string("newest"), "note": .string("News."),
            ])]),
            .reply([Support.text("Done.")]),
            .reply([proposal]), .reply([Support.text("Too long.")]),
            .reply([proposal]), .reply([Support.text("Done.")]),
        ]))
        _ = await Support.finish(engine, "Keep the mix under an hour")
        let separate = try #require(await Support.finish(engine, "Also make a smart playlist for news"))
        #expect(separate.drafts.map(\.name) == ["Mix", "News"])
        let short = try #require(await Support.finish(engine, "Make it as long as you can"))
        try #require(short.durationIssue == .tooLong)

        let longer = try #require(await Support.finish(engine, "Extend it to 75 minutes"))

        #expect(longer.drafts.first?.content == .manual(["ep-1", "ep-2"]))
    }

    @Test("An unmet time limit applies to a shorter retry and leaves a separate mix free")
    func retryTimeLimit() async throws {
        let engine = try Support.engine(ScriptedConversationTransport([
            .reply([Support.call("list_episodes")]),
            .reply([Support.call("propose_playlist", [
                "name": .string("Mix"), "episodes": .array([.string("e1"), .string("e2")]), "note": .string("Two."),
            ])]),
            .reply([Support.text("Too long.")]),
            .reply([Support.call("propose_playlist", [
                "name": .string("Mix"), "episodes": .array([.string("e2")]), "note": .string("One."),
            ])]),
            .reply([Support.text("Done.")]),
            .reply([Support.call("propose_playlist", [
                "name": .string("Tides"), "episodes": .array([.string("e2")]), "note": .string("One."),
            ])]),
            .reply([Support.text("Done.")]),
        ]))
        _ = await Support.finish(engine, "Under 40 minutes")

        let retry = try #require(await Support.finish(engine, "Try again with fewer"))

        #expect(retry.drafts.isEmpty)
        #expect(retry.durationIssue == .tooLong)

        let separate = try #require(await Support.finish(engine, "Make a separate mix about the tides"))
        #expect(separate.drafts.map(\.name) == ["Tides"])
    }

    @Test("A text reply cannot certify a draft with a missing length against a new time limit")
    func unverifiedFollowUp() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_episodes")]),
            .reply([Support.call("propose_playlist", [
                "name": .string("Mix"), "episodes": .array([.string("e1"), .string("e3")]), "note": .string("Two."),
            ])]),
            .reply([Support.text("Done.")]), .reply([Support.text("It already fits.")]),
        ])
        let engine = try Support.engine(transport)
        let mix = try #require(await Support.finish(engine, "A mix"))
        try #require(mix.drafts.count == 1)

        let result = try #require(await Support.finish(engine, "Keep it under two hours"))

        let request = try #require(transport.requests.last)
        let proposal = try #require(Support.toolResults(request).last)
        #expect(proposal["unknown_length"] == .integer(1))
        #expect(proposal["known_seconds"] == .integer(1_800))
        #expect(proposal["total_seconds"] == nil)
        #expect(proposal["total_minutes"] == nil)
        #expect(result.durationIssue == .unverified)
    }

    @Test("A proposal keeps only ids a tool returned, each once, tells the model what it dropped, and no request names a library ref")
    func handleValidation() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_episodes")]),
            .reply([Support.call("propose_playlist", [
                "name": .string("Mix"),
                "episodes": .array([.string("e2"), .string("e9"), .string("e2"), .string("e1")]),
                "note": .string("Two."),
            ])]),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport)
        var events: [String] = []

        for await event in await engine.run("a mix") {
            switch event {
            case .modelText: events.append("text")
            case .toolStarted: events.append("tool_started")
            case .toolFinished: events.append("tool_finished")
            case .drafted: events.append("drafted")
            case .turnFinished: events.append("turn")
            case .finished(let result): events.append("finished \(result.outcome.name) dropped \(result.droppedIDs)")
            }
        }

        #expect(await engine.drafts.map(\.content) == [.manual(["ep-2", "ep-1"])])
        #expect(Support.toolResults(transport.requests[2]).last.map(JSONWriter.string)
            == #"{"draft":"d1","accepted":2,"total_seconds":4500,"total_minutes":75,"dropped":[{"id":"e9","reason":"unknown id"},{"id":"e2","reason":"repeated"}]}"#)
        #expect(events == [
            "turn", "tool_started", "tool_finished",
            "turn", "tool_started", "tool_finished", "drafted",
            "turn", "text", "finished proposed dropped 2",
        ])
        let sent = JSONWriter.string(try OpenAIConversationMapping.body(for: try #require(transport.requests.last)).get())
        #expect(!["feed-a", "feed-b", "ep-1", "ep-2", "ep-3"].contains { sent.contains($0) })
    }

    @Test("A proposal can name only ids the model was sent before it replied", arguments: zip([
        [
            ScriptedConversationTransport.Step.reply([
                Support.call("list_episodes"),
                Support.call("propose_playlist", ["name": .string("Mix"), "episodes": .array([.string("e1")]), "note": .string("One.")]),
            ]),
            .reply([Support.text("Done.")]),
        ],
        [
            .reply([Support.call("search_episodes", ["query": .string("volcano"), "cursor": .integer(5)])]),
            .reply([Support.call("propose_playlist", ["name": .string("Mix"), "episodes": .array([.string("e1")]), "note": .string("One.")])]),
            .reply([Support.text("Done.")]),
        ],
        [
            .reply([
                Support.call("propose_smart_playlist", ["name": .string("New"), "state": .string("any"), "sort": .string("newest"), "note": .string("All.")]),
                Support.call("propose_smart_playlist", [
                    "name": .string("Old"), "state": .string("any"), "sort": .string("oldest"), "note": .string("All."), "replaces": .string("d1"),
                ]),
            ]),
            .reply([Support.text("Done.")]),
        ],
    ], [[], [], ["New"]]))
    func unsentHandles(_ steps: [ScriptedConversationTransport.Step], drafts: [String]) async throws {
        let engine = try Support.engine(ScriptedConversationTransport(steps))

        let result = await Support.finish(engine, "a mix")

        #expect(result?.drafts.map(\.name) == drafts)
    }

    @Test("A row the result cap cut was never sent, so its id is not one a proposal can use")
    func rowCutByResultCap() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_episodes")]),
            .reply([Support.call("propose_playlist", [
                "name": .string("Mix"), "episodes": .array([.string("e1"), .string("e2")]), "note": .string("Two."),
            ])]),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport, limits: ["max_result_chars": 150])

        let result = await Support.finish(engine, "a mix")

        #expect(Support.toolResults(transport.requests[1]).map(JSONWriter.string) == [
            #"{"rows":[{"id":"e1","show":"s1","title":"Harbor Lights","date":"2026-11-18","duration_seconds":1800,"min":30,"state":"unplayed"}],"total":3,"more":"c1"}"#,
        ])
        #expect(result?.drafts.map(\.content) == [.manual(["ep-1"])])
    }

    @Test("A later page of episodes hands over the filters of the call that opened it and the offset that page ran at")
    func laterPageRan() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_episodes", ["state": .string("unplayed"), "max_minutes": .integer(60), "limit": .integer(2)])]),
            .reply([Support.call("list_episodes", ["cursor": .string("c1")])]),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport)
        var handedOver: [PlaylistBuilderRanCall<String>?] = []
        var rowIDs: [[String?]?] = []

        for await case .toolFinished(_, let output, let ran) in await engine.run("short unplayed episodes") {
            handedOver.append(ran)
            rowIDs.append(output["rows"]?.arrayValue?.map { $0["id"]?.stringValue })
        }

        #expect(handedOver == [
            .episodes(PlaylistBuilderEpisodeQuery(state: .unplayed, maximumMinutes: 60, limit: 2), search: nil),
            .episodes(PlaylistBuilderEpisodeQuery(state: .unplayed, maximumMinutes: 60, offset: 2, limit: 2), search: nil),
        ])
        #expect(rowIDs == [["e1", "e2"], ["e3"]])
    }

    @Test("A first row longer than the result cap is sent with its text cut to fit")
    func firstRowCutToFit() async throws {
        let transport = ScriptedConversationTransport([.reply([Support.call("list_episodes")]), .reply([Support.text("Done.")])])
        let library = FakePlaylistLibrary(episodes: [
            FakePlaylistLibrary.episode("ep-1", show: "feed-a", title: String(repeating: "Harbor Lights ", count: 15), durationSeconds: 1_800),
        ])
        let engine = try Support.engine(transport, library: library, limits: ["max_result_chars": 128])

        _ = await Support.finish(engine, "a mix")

        #expect(Support.toolResults(transport.requests[1]).map(JSONWriter.string) == [
            #"{"rows":[{"id":"e1","show":"s1","title":"Harbor Lights…","date":"2026-11-18","duration_seconds":1800,"min":30,"state":"unplayed"}],"total":1}"#,
        ])
    }

    @Test("The show list fits its page to a result cap of its own", arguments: zip(
        [["max_result_chars": 150, "list_shows_max_result_chars": 250], ["max_result_chars": 1000, "list_shows_max_result_chars": 150]],
        [
            #"{"rows":[{"id":"s1","title":"Morning Brief","language":"en","episodes":2,"unplayed":1,"about":"A show."},{"id":"s2","title":"Deep Field","language":"en","episodes":2,"unplayed":1,"about":"A show."}]}"#,
            #"{"rows":[{"id":"s1","title":"Morning Brief","language":"en","episodes":2,"unplayed":1,"about":"A show."}],"more":"c1"}"#,
        ]
    ))
    func showListCap(limits: [String: Int], expected: String) async throws {
        let transport = ScriptedConversationTransport([.reply([Support.call("list_shows")]), .reply([Support.text("Done.")])])
        let engine = try Support.engine(transport, limits: limits)

        _ = await Support.finish(engine, "my shows")

        #expect(Support.toolResults(transport.requests[1]).map(JSONWriter.string) == [expected])
    }

    @Test("A smart proposal whose named shows are all unknown is refused, never read as every show")
    func smartProposalLosingEveryShow() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("propose_smart_playlist", [
                "name": .string("News"), "shows": .array([.string("s7")]), "state": .string("unplayed"),
                "sort": .string("newest"), "note": .string("News shows."),
            ])]),
            .reply([Support.text("Sorry.")]),
        ])
        let engine = try Support.engine(transport)

        let result = await Support.finish(engine, "my news shows")

        #expect(Support.toolResults(transport.requests[1]).map(JSONWriter.string) == [
            #"{"error":"No show id was valid, so nothing was proposed. Use ids from list_shows.","dropped":[{"id":"s7","reason":"unknown id"}]}"#,
        ])
        #expect(result?.drafts.isEmpty == true)
        #expect(result?.outcome == .noProposal)
    }

    @Test("A call that names an argument twice is refused, so a smart proposal cannot widen to every show")
    func repeatedArgument() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("propose_smart_playlist", [
                "name": .string("News"), "shows": .null, "shows": .array([.string("s9")]), "state": .string("unplayed"),
                "sort": .string("newest"), "note": .string("News shows."),
            ])]),
            .reply([Support.text("Sorry.")]),
        ])
        let engine = try Support.engine(transport)

        let result = await Support.finish(engine, "my news shows")

        #expect(result?.drafts.isEmpty == true)
    }

    @Test("A follow-up continues the conversation with the ids it already has")
    func followUp() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_episodes")]),
            .reply([Support.text("Found three.")]),
            .reply([Support.call("propose_playlist", ["name": .string("Mix"), "episodes": .array([.string("e3")]), "note": .string("One.")])]),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport)

        _ = await Support.finish(engine, "list them")
        let result = await Support.finish(engine, "make a mix of the last one")

        #expect(transport.requests[2].items.first == .userText("list them"))
        #expect(result?.drafts.map(\.content) == [.manual(["ep-3"])])
        #expect(result?.outcome == .proposed)
    }

    @Test("A request after one that got no reply takes its place in the conversation")
    func requestAfterAnUnansweredOne() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.text("Found three.")]),
            .fail(.timeout),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport)

        _ = await Support.finish(engine, "list them")
        _ = await Support.finish(engine, "only the short ones")
        _ = await Support.finish(engine, "only the long ones")

        try #require(transport.requests.count == 3)
        #expect(transport.requests[2].items == [
            .userText("list them"),
            .model(Support.text("Found three.")),
            .userText("only the long ones"),
        ])
    }

    @Test("A tool result drops links and addresses from publisher text and keeps ordinary abbreviations", arguments: zip(
        [
            "See https://example.com/a?b=c now", "mail host@example.com today", "visit example.com/feed",
            "visit www.Example.com.", "at feeds.example.org today", "the end.Next one", "zero\u{200B}width and\u{0007}bell",
            "in the u.s. today", "at 9 a.m. sharp", "until 5 p.m. daily", "fruit, e.g. apples", "that is, i.e. this",
            "cats vs. dogs", "ranked no. 1 again", "dr. who returns",
            "feed at //192.0.2.1/private/feed.xml now", "at 192.0.2.1:8080/feed now", "rated 4.5/5 overall",
            "this and/or. that", "open 24/7 daily", "tea w/ milk", "Listen at 192.0.2.1/", "RSS:192.0.2.1/private/feed.xml here",
            "feed example.com?x=1 here", "at example.com:8080 now", "Note:this one", "at 3:16 today",
            "listen at example.org#listen now", "call tel:+15555550100 now", "text sms:+15555550100 now", "the C# column",
            "say [call](tel:+15555550100) now", "the SMS:email ratio was 2:1", "listen at 192.0.2.1#listen now",
            "go [listen](192.0.2.1#listen) now", "Hotel:5 stars", String(repeating: "1", count: 2_000_000) + "#a",
            "Release v10.2.3.4: bug fixes",
        ],
        [
            "See now", "mail today", "visit",
            "visit", "at today", "the end.Next one", "zerowidth and bell",
            "in the u.s. today", "at 9 a.m. sharp", "until 5 p.m. daily", "fruit, e.g. apples", "that is, i.e. this",
            "cats vs. dogs", "ranked no. 1 again", "dr. who returns",
            "feed at now", "at now", "rated overall",
            "this and/or. that", "open 24/7 daily", "tea w/ milk", "Listen at", "here",
            "feed here", "at now", "Note:this one", "at 3:16 today",
            "listen at now", "call now", "text now", "the C# column",
            "say now", "the SMS:email ratio was 2:1", "listen at now",
            "go now", "Hotel:5 stars", String(repeating: "1", count: 200) + "…",
            "Release v10.2.3.4: bug fixes",
        ]
    ))
    func scrubber(text: String, expected: String) async throws {
        let transport = ScriptedConversationTransport([.reply([Support.call("list_shows")]), .reply([Support.text("Done.")])])
        let library = FakePlaylistLibrary(shows: [FakePlaylistLibrary.show("feed-a", "Morning Brief", about: text)])
        let engine = try Support.engine(transport, library: library)

        _ = await Support.finish(engine, "news")

        #expect(Support.toolResults(transport.requests[1]).first?["rows"]?.arrayValue?.first?["about"] == .string(expected))
    }

    // MARK: Policy

    @Test("A limits block with a misspelt cap is refused")
    func misspeltLimit() {
        var limits = Support.limits
        limits["max_turn"] = limits.removeValue(forKey: "max_turns")

        #expect(throws: PlaylistBuilderPolicyError.limits) {
            try PlaylistBuilderLimits(json: .object(limits.sorted { $0.key < $1.key }.map { JSONMember($0.key, .integer($0.value)) }))
        }
    }
}
