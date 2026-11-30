import Foundation
import OpenCastAnalysisProviders
import Synchronization

nonisolated final class AnalysisUITestConversationClient: AnalysisHTTPClient {
    private static let outOfScript = AnalysisHTTPResponse(
        status: 400,
        contentType: "application/json",
        body: Data(#"{"error":{"code":400,"message":"fixture refusal","status":"INVALID_ARGUMENT"}}"#.utf8)
    )

    private let state: Mutex<(script: [Result<AnalysisHTTPResponse, AnalysisHTTPFailure>], sent: [AnalysisHTTPRequest])>

    init(_ script: [Result<AnalysisHTTPResponse, AnalysisHTTPFailure>]) {
        state = Mutex((script, []))
    }

    var sent: [AnalysisHTTPRequest] {
        state.withLock { $0.sent }
    }

    func send(
        _ request: AnalysisHTTPRequest,
        timeoutSeconds: Double,
        maximumBodyBytes: Int
    ) async throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse {
        let next = state.withLock { state in
            state.sent.append(request)
            return state.script.isEmpty ? .success(Self.outOfScript) : state.script.removeFirst()
        }
        switch next {
        case .success(let response):
            return response
        case .failure(let failure):
            throw failure
        }
    }
}
