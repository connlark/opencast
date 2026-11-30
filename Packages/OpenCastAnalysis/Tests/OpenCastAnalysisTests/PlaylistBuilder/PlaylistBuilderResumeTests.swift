@testable import OpenCastAnalysis
import Testing

@Suite("Playlist builder Continue")
struct PlaylistBuilderResumeTests {
    typealias Support = PlaylistBuilderTestSupport

    private static func resume(_ engine: Support.Engine) async -> Support.Engine.Result? {
        var result: Support.Engine.Result?
        for await case .finished(let finished) in await engine.resume() { result = finished }
        return result
    }

    @Test("Continuing a failed request sends its conversation again as the same turn, and its counts carry on")
    func resumeContinuesTheRequest() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_shows")]),
            .fail(.timeout),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport)

        let failed = await Support.finish(engine, "a mix")
        let resumed = await Self.resume(engine)

        #expect(failed?.outcome == .failed(.timeout))
        #expect(transport.requests.count == 3)
        #expect(transport.requests[2].items == transport.requests[1].items)
        #expect(transport.requests.map(\.turnIndex) == [0, 1, 1])
        #expect(transport.requests.map(\.sendIndex) == [0, 0, 1])
        #expect(resumed?.outcome == .noProposal)
        #expect(resumed?.progress.sends == 3)
        #expect(resumed?.progress.toolCalls == 1)
    }

    @Test("A request that used its last turn is not continued past the turn cap")
    func resumeHoldsTheTurnCap() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_shows")]),
            .fail(.timeout),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport, limits: ["max_turns": 2])

        _ = await Support.finish(engine, "a mix")
        let resumed = await Self.resume(engine)

        #expect(transport.requests.count == 2)
        #expect(resumed?.outcome == .capReached)
        #expect(resumed?.limit == .turns)
    }

    @Test("Continue after a request that did not fail sends nothing")
    func resumeAfterAFinishedRequestIsRefused() async throws {
        let transport = ScriptedConversationTransport([.reply([Support.text("Nothing fits.")]), .reply([Support.text("Again.")])])
        let engine = try Support.engine(transport)

        _ = await Support.finish(engine, "a mix")
        let resumed = await Self.resume(engine)

        #expect(resumed?.outcome == .stopped)
        #expect(transport.requests.count == 1)
    }

    @Test("Continue after a failure that needs something changed first sends nothing")
    func resumeAfterAFinalFailureIsRefused() async throws {
        let transport = ScriptedConversationTransport([
            .reply([Support.call("list_shows")]),
            .fail(.freeTier),
            .reply([Support.text("Done.")]),
        ])
        let engine = try Support.engine(transport)

        _ = await Support.finish(engine, "a mix")
        let resumed = await Self.resume(engine)

        #expect(resumed?.outcome == .stopped)
        #expect(transport.requests.count == 2)
    }
}
