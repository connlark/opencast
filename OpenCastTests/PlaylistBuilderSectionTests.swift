import OpenCastAnalysis
import Testing
@testable import OpenCast

@Suite("Playlist builder sections")
struct PlaylistBuilderSectionTests {
    struct Shape: Equatable, Sendable {
        let requestIDs: [Int]
        let stepIDs: [Int]
        let isDrawn: Bool
        let card: PlaylistBuilderSection.Card
    }

    typealias Case = ([PlaylistBuilderSessionRequest], [PlaylistBuilderStep], [Shape])

    static func entry(
        _ id: Int,
        from firstStepID: Int,
        _ ending: PlaylistBuilderSession.Ending?,
        limit: PlaylistBuilderLimit? = nil,
        closingText: String? = nil,
        madeDraft: Bool = false,
        text: String? = nil
    ) -> PlaylistBuilderSessionRequest {
        PlaylistBuilderSessionRequest(
            id: id,
            text: text ?? "request \(id)",
            firstStepID: firstStepID,
            ending: ending,
            limit: limit,
            closingText: closingText,
            madeDraft: madeDraft
        )
    }

    static func tool(_ id: Int, _ state: PlaylistBuilderStep.State = .finished(rows: 3, total: nil)) -> PlaylistBuilderStep {
        PlaylistBuilderStep(id: id, kind: .tool(PlaylistBuilderStepCall(tool: .listEpisodes)), state: state)
    }

    static func note(_ id: Int) -> PlaylistBuilderStep {
        PlaylistBuilderStep(id: id, kind: .note("Looking."), state: .finished(rows: nil, total: nil))
    }

    @Test(
        "Entries become sections that say which steps and entries are drawn and which card each shows",
        arguments: [
            (
                [
                    entry(0, from: 0, .consentRequired, text: "news this week"),
                    entry(1, from: 3, .proposed, madeDraft: true, text: "news this week"),
                ],
                [tool(0), note(1), tool(2, .refused), tool(3)],
                [Shape(requestIDs: [0, 1], stepIDs: [0, 3], isDrawn: true, card: .closed(limitWarning: false))]
            ),
            (
                [entry(0, from: 0, .consentRequired), entry(1, from: 1, nil)],
                [tool(0), tool(1, .running)],
                [
                    Shape(requestIDs: [0], stepIDs: [0], isDrawn: true, card: .open(stopped: false)),
                    Shape(requestIDs: [1], stepIDs: [1], isDrawn: true, card: .running),
                ]
            ),
            (
                [
                    entry(0, from: 0, .failed(.timeout)),
                    entry(1, from: 0, .noProposal, closingText: "Nothing about bees."),
                    entry(2, from: 0, .stopped),
                ],
                [],
                [
                    Shape(requestIDs: [0], stepIDs: [], isDrawn: false, card: .open(stopped: false)),
                    Shape(requestIDs: [1], stepIDs: [], isDrawn: true, card: .open(stopped: false)),
                    Shape(requestIDs: [2], stepIDs: [], isDrawn: false, card: .open(stopped: true)),
                ]
            ),
            (
                [entry(0, from: 0, .failed(.dailyLimit))],
                [],
                [Shape(requestIDs: [0], stepIDs: [], isDrawn: true, card: .open(stopped: false))]
            ),
            (
                [entry(0, from: 0, .limitReached(.turns)), entry(1, from: 1, .failed(.missingSignature))],
                [tool(0)],
                [
                    Shape(requestIDs: [0], stepIDs: [0], isDrawn: true, card: .open(stopped: false)),
                    Shape(requestIDs: [1], stepIDs: [], isDrawn: true, card: .none),
                ]
            ),
            (
                [entry(0, from: 0, .limitReached(.tokens))],
                [],
                [Shape(requestIDs: [0], stepIDs: [], isDrawn: true, card: .none)]
            ),
            (
                [entry(0, from: 0, .freeTierKey)],
                [],
                [Shape(requestIDs: [0], stepIDs: [], isDrawn: false, card: .open(stopped: false))]
            ),
            (
                [entry(0, from: 0, .noProposal), entry(1, from: 1, .freeTierKey)],
                [tool(0)],
                [
                    Shape(requestIDs: [0], stepIDs: [0], isDrawn: true, card: .open(stopped: false)),
                    Shape(requestIDs: [1], stepIDs: [], isDrawn: true, card: .open(stopped: false)),
                ]
            ),
            (
                [
                    entry(0, from: 0, .proposed, limit: .turns, madeDraft: true),
                    entry(1, from: 1, .proposed, limit: .tokens, madeDraft: true),
                    entry(2, from: 2, .proposed, limit: .toolCalls),
                    entry(3, from: 3, .proposed, limit: .tokens),
                ],
                [tool(0), tool(1), tool(2)],
                [
                    Shape(requestIDs: [0], stepIDs: [0], isDrawn: true, card: .closed(limitWarning: true)),
                    Shape(requestIDs: [1], stepIDs: [1], isDrawn: true, card: .closed(limitWarning: false)),
                    Shape(requestIDs: [2], stepIDs: [2], isDrawn: true, card: .open(stopped: false)),
                    Shape(requestIDs: [3], stepIDs: [], isDrawn: false, card: .none),
                ]
            ),
            (
                [
                    entry(0, from: 0, .failed(.timeout), madeDraft: true),
                    entry(1, from: 1, .stopped, madeDraft: true),
                    entry(2, from: 2, .stopped),
                ],
                [tool(0), tool(1), tool(2)],
                [
                    Shape(requestIDs: [0], stepIDs: [0], isDrawn: true, card: .closed(limitWarning: false)),
                    Shape(requestIDs: [1], stepIDs: [1], isDrawn: true, card: .closed(limitWarning: false)),
                    Shape(requestIDs: [2], stepIDs: [2], isDrawn: true, card: .open(stopped: true)),
                ]
            ),
            (
                [
                    entry(0, from: 0, .noProposal),
                    entry(1, from: 1, .failed(.dailyLimit)),
                    entry(2, from: 2, .consentRequired),
                ],
                [tool(0), tool(1), tool(2)],
                [
                    Shape(requestIDs: [0], stepIDs: [0], isDrawn: true, card: .open(stopped: false)),
                    Shape(requestIDs: [1], stepIDs: [1], isDrawn: true, card: .open(stopped: false)),
                    Shape(requestIDs: [2], stepIDs: [2], isDrawn: true, card: .open(stopped: false)),
                ]
            ),
        ] as [Case]
    )
    func sections(
        requests: [PlaylistBuilderSessionRequest],
        steps: [PlaylistBuilderStep],
        expected: [Shape]
    ) {
        let shapes = PlaylistBuilderSection.all(requests: requests, steps: steps).map {
            Shape(requestIDs: $0.requestIDs, stepIDs: $0.steps.map(\.id), isDrawn: $0.isDrawn, card: $0.card)
        }
        #expect(shapes == expected)
    }
}
