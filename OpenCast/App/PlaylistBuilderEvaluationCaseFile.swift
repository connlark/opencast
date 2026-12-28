#if DEBUG
import Foundation
import OpenCastAnalysis

nonisolated struct PlaylistBuilderEvaluationCaseFile: Decodable, Sendable {
    nonisolated struct Case: Decodable, Sendable {
        var id: String
        var libraryFile: String
        var request: String
        var followUps: [String]?
        var referenceDate: String?
        /// Text a library tool's result must carry to the provider for the case to count.
        var marker: String?
        /// Unscored, a fixture key the import cannot match one to one does not stop the case.
        var scored: Bool?
        var script: String?
        var scriptSearch: String?

        var requests: [String] {
            [request] + (followUps ?? [])
        }
    }

    nonisolated struct Attempt: Codable, Sendable, Equatable {
        var reservation: String?
        var caseID: String?
        var provider: String?
        var model: String?
        var requests: Int?
        var inputBudgetTokens: Int?
        var maxOutputTokens: Int?

        enum CodingKeys: String, CodingKey {
            case reservation
            case caseID = "case"
            case provider
            case model
            case requests
            case inputBudgetTokens
            case maxOutputTokens
        }
    }

    nonisolated struct Bound: Sendable {
        let evaluationCase: Case
        let reservation: String
        let provider: AnalysisProvider
        let model: String
        let inputBudgetTokens: Int
        let maxOutputTokens: Int
    }

    nonisolated enum Refusal: LocalizedError, Equatable {
        case unknownFormat
        case noCase
        case noAttempt
        case missing(String)
        case unknownProvider(String)
        case otherReservation
        case otherCase
        case otherRequestCount

        var errorDescription: String? {
            switch self {
            case .unknownFormat: "cases.json is not in the \(PlaylistBuilderEvaluationCaseFile.format) format."
            case .noCase: "cases.json holds no case."
            case .noAttempt: "cases.json has no attempt."
            case .missing(let field): "The attempt has no \(field)."
            case .unknownProvider(let name): "The attempt's provider \(name) is neither google nor openai."
            case .otherReservation: "The attempt is for another reservation than this launch's."
            case .otherCase: "The attempt is for another case."
            case .otherRequestCount: "The attempt's request count is not the case's."
            }
        }
    }

    /// A single `case` object, so a runner that reads a `cases` array cannot decode the file at all.
    static let format = "playlist-builder-cases/2"

    var format: String?
    var referenceDate: String?
    var attempt: Attempt?
    var evaluationCase: Case?

    enum CodingKeys: String, CodingKey {
        case format
        case referenceDate
        case attempt
        case evaluationCase = "case"
    }

    static func read(_ data: Data) throws -> PlaylistBuilderEvaluationCaseFile {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Self.self, from: data)
    }

    func bound(reservation launchReservation: String) throws(Refusal) -> Bound {
        guard format == Self.format else {
            throw .unknownFormat
        }
        guard let evaluationCase else {
            throw .noCase
        }
        guard let attempt else {
            throw .noAttempt
        }
        guard let reservation = attempt.reservation, !reservation.isEmpty else { throw .missing("reservation") }
        guard let caseID = attempt.caseID else { throw .missing("case") }
        guard let providerName = attempt.provider else { throw .missing("provider") }
        guard let model = attempt.model, !model.isEmpty else { throw .missing("model") }
        guard let requests = attempt.requests else { throw .missing("requests") }
        guard let budget = attempt.inputBudgetTokens, budget > 0 else { throw .missing("input budget") }
        guard let outputCap = attempt.maxOutputTokens, outputCap > 0 else { throw .missing("output cap") }
        guard let provider = AnalysisProvider(rawValue: providerName), provider != .custom else {
            throw .unknownProvider(providerName)
        }
        guard reservation == launchReservation else {
            throw .otherReservation
        }
        guard caseID == evaluationCase.id else {
            throw .otherCase
        }
        guard requests == evaluationCase.requests.count else {
            throw .otherRequestCount
        }
        return Bound(
            evaluationCase: evaluationCase,
            reservation: reservation,
            provider: provider,
            model: model,
            inputBudgetTokens: budget,
            maxOutputTokens: outputCap
        )
    }
}
#endif
