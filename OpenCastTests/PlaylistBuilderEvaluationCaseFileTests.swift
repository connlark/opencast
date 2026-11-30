#if DEBUG
import Foundation
import OpenCastAnalysis
import Testing
@testable import OpenCast

@Suite("Playlist builder evaluation case file")
struct PlaylistBuilderEvaluationCaseFileTests {
    @Test("A launch's case file is refused unless it holds one case and a whole attempt for it and this launch's reservation", arguments: zip(
        [
            #"{"format":"playlist-builder-cases/1","cases":[{"id":"C01","library_file":"L50.sqlite","request":"r"}],"attempt":{"reservation":"r1","case":"C01","provider":"google","model":"gemini-4-hydrogen","requests":1,"input_budget_tokens":270000,"max_output_tokens":8192}}"#,
            #"{"format":"playlist-builder-cases/2","cases":[{"id":"C01","library_file":"L50.sqlite","request":"r"},{"id":"C05","library_file":"L50.sqlite","request":"r"}],"attempt":{"reservation":"r1","case":"C01","provider":"google","model":"gemini-4-hydrogen","requests":1,"input_budget_tokens":270000,"max_output_tokens":8192}}"#,
            #"{"format":"playlist-builder-cases/2","case":{"id":"C01","library_file":"L50.sqlite","request":"r"}}"#,
            #"{"format":"playlist-builder-cases/2","case":{"id":"C01","library_file":"L50.sqlite","request":"r"},"attempt":{"reservation":"r1","case":"C01","provider":"google","requests":1,"input_budget_tokens":270000,"max_output_tokens":8192}}"#,
            #"{"format":"playlist-builder-cases/2","case":{"id":"C01","library_file":"L50.sqlite","request":"r"},"attempt":{"reservation":"r1","case":"C01","provider":"google","model":"gemini-4-hydrogen","requests":1,"max_output_tokens":8192}}"#,
            #"{"format":"playlist-builder-cases/2","case":{"id":"C01","library_file":"L50.sqlite","request":"r"},"attempt":{"reservation":"r2","case":"C01","provider":"google","model":"gemini-4-hydrogen","requests":1,"input_budget_tokens":270000,"max_output_tokens":8192}}"#,
            #"{"format":"playlist-builder-cases/2","case":{"id":"C01","library_file":"L50.sqlite","request":"r"},"attempt":{"reservation":"r1","case":"C13","provider":"google","model":"gemini-4-hydrogen","requests":1,"input_budget_tokens":270000,"max_output_tokens":8192}}"#,
            #"{"format":"playlist-builder-cases/2","case":{"id":"C13","library_file":"L50.sqlite","request":"r","follow_ups":["f"]},"attempt":{"reservation":"r1","case":"C13","provider":"google","model":"gemini-4-hydrogen","requests":1,"input_budget_tokens":270000,"max_output_tokens":8192}}"#,
        ],
        [
            PlaylistBuilderEvaluationCaseFile.Refusal.unknownFormat, .noCase, .noAttempt, .missing("model"), .missing("input budget"),
            .otherReservation, .otherCase, .otherRequestCount,
        ]
    ))
    func refused(json: String, refusal: PlaylistBuilderEvaluationCaseFile.Refusal) throws {
        let file = try PlaylistBuilderEvaluationCaseFile.read(Data(json.utf8))

        #expect(throws: refusal) { try file.bound(reservation: "r1") }
    }

    @Test("A case file with one case and its whole attempt binds the attempt's provider, model and budget")
    func bound() throws {
        let json = #"{"format":"playlist-builder-cases/2","case":{"id":"C13","library_file":"L50.sqlite","request":"r","follow_ups":["f"]},"attempt":{"reservation":"r1","case":"C13","provider":"openai","model":"gpt-6.1-sol","requests":2,"input_budget_tokens":120000,"max_output_tokens":4096}}"#

        let bound = try PlaylistBuilderEvaluationCaseFile.read(Data(json.utf8)).bound(reservation: "r1")

        #expect(bound.reservation == "r1")
        #expect(bound.provider == .openai)
        #expect(bound.model == "gpt-6.1-sol")
        #expect(bound.inputBudgetTokens == 120_000)
        #expect(bound.maxOutputTokens == 4096)
        #expect(bound.evaluationCase.requests == ["r", "f"])
    }
}
#endif
