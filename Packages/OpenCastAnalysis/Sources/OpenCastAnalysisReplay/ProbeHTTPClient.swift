import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import Synchronization

/// Probe only: sends what no shipped path would, to learn how a provider answers. It sits in
/// front of the recorder, so every request it alters or adds is metered and recorded like any
/// other.
final class ProbeHTTPClient: AnalysisHTTPClient {
    enum Probe: String, Sendable {
        /// The second turn goes out with every thought signature removed.
        case stripSignature = "strip-signature"
        /// Before each later turn, counts its input tokens with and without the reasoning items.
        case countReasoning = "count-reasoning"
    }

    private let inner: any AnalysisHTTPClient
    private let probe: Probe
    private let countURL: URL?
    private let state = Mutex<(generateSends: Int, findings: [JSONValue])>((0, []))

    init(inner: any AnalysisHTTPClient, probe: Probe, endpoint: AnalysisProviderEndpoint) {
        self.inner = inner
        self.probe = probe
        var base = endpoint.baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        countURL = URL(string: base + endpoint.countTokensPath)
    }

    var findings: [JSONValue] { state.withLock { $0.findings } }

    func send(
        _ request: AnalysisHTTPRequest,
        timeoutSeconds: Double,
        maximumBodyBytes: Int
    ) async throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse {
        guard AnalysisExchangeRecord.kind(of: request) == .generate,
              let body = request.body.flatMap({ try? JSONParser.parse(String(decoding: $0, as: UTF8.self)) })
        else {
            return try await inner.send(request, timeoutSeconds: timeoutSeconds, maximumBodyBytes: maximumBodyBytes)
        }
        let turn = state.withLock { state in
            state.generateSends += 1
            return state.generateSends
        }
        var outgoing = request
        switch probe {
        case .stripSignature:
            if turn == 2 { outgoing.body = Data(JSONWriter.string(Self.removing(member: "thoughtSignature", from: body)).utf8) }
        case .countReasoning:
            if turn >= 2, let countURL {
                let input = body["input"]?.arrayValue ?? []
                let kept = input.filter { $0["type"]?.stringValue != "reasoning" }
                var finding = [
                    JSONMember("turn", .integer(turn)),
                    JSONMember("reasoning_items", .integer(input.count - kept.count)),
                ]
                for (name, items) in [("input_tokens", input), ("input_tokens_without_reasoning", kept)] {
                    var members = OpenAIResponsesMapping.countBody(body).objectMembers ?? []
                    members = members.map { $0.key == "input" ? JSONMember("input", .array(items)) : $0 }
                    let count = AnalysisHTTPRequest(
                        method: "POST",
                        url: countURL,
                        headers: request.headers,
                        body: Data(JSONWriter.string(.object(members)).utf8)
                    )
                    let reply = try? await inner.send(count, timeoutSeconds: 30, maximumBodyBytes: maximumBodyBytes)
                    var counted = JSONValue.null
                    if let reply, (200..<300).contains(reply.status),
                       case .number(.unsigned(let tokens))? = (try? JSONParser.parse(String(decoding: reply.body, as: UTF8.self)))?["input_tokens"] {
                        counted = .number(.unsigned(tokens))
                    }
                    finding.append(JSONMember(name, counted))
                    finding.append(JSONMember(name + "_status", reply.map { .integer($0.status) } ?? .null))
                }
                state.withLock { $0.findings.append(.object(finding)) }
            }
        }
        return try await inner.send(outgoing, timeoutSeconds: timeoutSeconds, maximumBodyBytes: maximumBodyBytes)
    }

    static func removing(member name: String, from value: JSONValue) -> JSONValue {
        switch value {
        case .array(let values):
            .array(values.map { removing(member: name, from: $0) })
        case .object(let members):
            .object(members.filter { $0.key != name }.map { JSONMember($0.key, removing(member: name, from: $0.value)) })
        case .null, .bool, .number, .string, .unpairedSurrogateString, .unrepresentableNumber, .tooDeepContainer:
            value
        }
    }
}

extension ProbeHTTPClient: CustomStringConvertible, CustomReflectable {
    var description: String { "ProbeHTTPClient(\(probe.rawValue))" }
    var customMirror: Mirror { Mirror(self, children: []) }
}
