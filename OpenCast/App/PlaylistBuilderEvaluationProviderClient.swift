#if DEBUG
import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import Synchronization

nonisolated final class PlaylistBuilderEvaluationProviderClient: AnalysisHTTPClient {
    nonisolated struct Dispatch: Sendable {
        var start: ContinuousClock.Instant
        var end: ContinuousClock.Instant?
        var requestBytes: Int
        var status: Int?
        var failure: AnalysisHTTPFailure?
        var usage: AnalysisBilledUsage?
        /// The billed usage once a reply reports it; until then half the bytes, rounded up, and the
        /// whole output cap.
        var counted: AnalysisBilledUsage

        var isAnswered: Bool {
            end != nil
        }
    }

    nonisolated struct Tally: Sendable {
        var dispatches: [Dispatch] = []
        var forwardedBytes = 0
        var refusedOffModel = 0
        var refusedOverBudget = 0
        var markerDelivered = false
        /// Results the app sent that report an error, a call to an unknown tool's among them.
        var toolErrorsForwarded = 0

        var hasDispatchInFlight: Bool {
            dispatches.contains { !$0.isAnswered }
        }
    }

    private static let libraryTools: Set<String> = [
        PlaylistBuilderTool.listShows.rawValue,
        PlaylistBuilderTool.listEpisodes.rawValue,
        PlaylistBuilderTool.searchEpisodes.rawValue,
        PlaylistBuilderTool.getEpisodes.rawValue,
        PlaylistBuilderTool.listPlaylists.rawValue,
    ]

    private let inner: any AnalysisHTTPClient
    private let provider: AnalysisProvider
    private let model: String
    private let inputBudgetTokens: Int
    private let outputCap: Int
    private let marker: String?
    private let state = Mutex(Tally())
    /// Every item a reply carried, as the app's writer would send it back.
    private let providerItems = Mutex(Set<String>())

    init(
        _ inner: any AnalysisHTTPClient,
        provider: AnalysisProvider,
        model: String,
        inputBudgetTokens: Int,
        outputCap: Int,
        marker: String?
    ) {
        self.inner = inner
        self.provider = provider
        self.model = model
        self.inputBudgetTokens = inputBudgetTokens
        self.outputCap = outputCap
        self.marker = marker
    }

    var tally: Tally {
        state.withLock { $0 }
    }

    func send(
        _ request: AnalysisHTTPRequest,
        timeoutSeconds: Double,
        maximumBodyBytes: Int
    ) async throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse {
        let bytes = request.body?.count ?? 0
        let body = request.body.flatMap { try? JSONParser.parse(String(decoding: $0, as: UTF8.self)) }
        guard requestedModel(request, body: body) == model else {
            state.withLock { $0.refusedOffModel += 1 }
            throw .network
        }
        let ceiling = AnalysisBilledUsage(input: UInt64((bytes + 1) / 2), cached: 0, write: 0, output: UInt64(outputCap), reasoning: 0)
        // Tallied at its ceiling before it leaves, so a report written while it is in flight counts it.
        let index: Int? = state.withLock { tally in
            guard (tally.forwardedBytes + bytes + 1) / 2 <= inputBudgetTokens else {
                tally.refusedOverBudget += 1
                return nil
            }
            tally.forwardedBytes += bytes
            tally.dispatches.append(Dispatch(start: .now, requestBytes: bytes, counted: ceiling))
            return tally.dispatches.count - 1
        }
        guard let index else {
            throw .network
        }
        let returned = providerItems.withLock { $0 }
        let results = body.map { appWrittenResults(in: $0, excluding: returned) } ?? []
        let carriesMarker = marker.map { marker in
            Self.texts(in: results.filter { Self.libraryTools.contains($0.name) }.map(\.output))
                .contains { $0.range(of: marker, options: .caseInsensitive) != nil }
        } ?? false
        // Every request repeats the conversation's earlier results, so the latest holds them all.
        let errors = results.count(where: { $0.output["error"] != nil })
        state.withLock { $0.toolErrorsForwarded = max($0.toolErrorsForwarded, errors) }
        do throws(AnalysisHTTPFailure) {
            let response = try await inner.send(request, timeoutSeconds: timeoutSeconds, maximumBodyBytes: maximumBodyBytes)
            let text = String(decoding: response.body, as: UTF8.self)
            let usage = AnalysisBilledUsage.billed(provider: provider, body: text)
            if provider == .openai, let items = (try? JSONParser.parse(text))?["output"]?.arrayValue {
                providerItems.withLock { $0.formUnion(items.map { JSONWriter.string($0) }) }
            }
            state.withLock { tally in
                tally.dispatches[index].end = .now
                tally.dispatches[index].status = response.status
                tally.dispatches[index].usage = usage
                tally.dispatches[index].counted = usage ?? ceiling
                tally.markerDelivered = tally.markerDelivered || carriesMarker && (200..<300).contains(response.status)
            }
            return response
        } catch {
            state.withLock { tally in
                tally.dispatches[index].end = .now
                tally.dispatches[index].failure = error
            }
            throw error
        }
    }

    private func requestedModel(_ request: AnalysisHTTPRequest, body: JSONValue?) -> String? {
        switch provider {
        case .google:
            let path = request.url.path(percentEncoded: false)
            guard let models = path.range(of: "/models/") else {
                return nil
            }
            return path[models.upperBound...].split(separator: ":", maxSplits: 1).first.map(String.init)
        case .openai:
            return body?["model"]?.stringValue
        case .custom:
            return nil
        }
    }

    /// Every tool result the app wrote into a request. A model's own turn is sent back as it
    /// arrived, so nothing inside one counts, whatever its shape.
    private func appWrittenResults(in body: JSONValue, excluding returned: Set<String>) -> [(name: String, output: JSONValue)] {
        var results: [(name: String, output: JSONValue)] = []
        switch provider {
        case .google:
            for content in body["contents"]?.arrayValue ?? [] where content["role"]?.stringValue == "user" {
                for part in content["parts"]?.arrayValue ?? [] {
                    guard part.objectMembers?.count == 1,
                          let response = part["functionResponse"],
                          let name = response["name"]?.stringValue,
                          let output = response["response"]
                    else {
                        continue
                    }
                    results.append((name, output))
                }
            }
        case .openai:
            let items = body["input"]?.arrayValue ?? []
            var names: [String: String] = [:]
            for item in items where item["type"]?.stringValue == "function_call" {
                if let callID = item["call_id"]?.stringValue, let name = item["name"]?.stringValue {
                    names[callID] = name
                }
            }
            // Exactly the members the app writes for a result, holding the object it writes, and no
            // item a reply carried in: those go back to the provider as they arrived.
            for item in items where item.objectMembers?.map(\.key) == ["type", "call_id", "output"]
                && item["type"]?.stringValue == "function_call_output" && !returned.contains(JSONWriter.string(item)) {
                guard let output = item["output"]?.stringValue.flatMap({ try? JSONParser.parse($0) }), output.objectMembers != nil else {
                    continue
                }
                results.append((item["call_id"]?.stringValue.flatMap { names[$0] } ?? "", output))
            }
        case .custom:
            return []
        }
        return results
    }

    private static func texts(in values: [JSONValue]) -> [String] {
        var texts: [String] = []
        func collect(_ value: JSONValue) {
            switch value {
            case .string(let text): texts.append(text)
            case .array(let values): values.forEach(collect)
            case .object(let members): members.forEach { collect($0.value) }
            default: break
            }
        }
        values.forEach(collect)
        return texts
    }
}
#endif
