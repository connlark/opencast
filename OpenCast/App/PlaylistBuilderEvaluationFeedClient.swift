#if DEBUG
import Foundation
import OpenCastCore
import Synchronization

nonisolated final class PlaylistBuilderEvaluationFeedClient: OpenCastHTTPClient {
    private let files: [String: URL]
    private let refused = Mutex(0)

    init(files: [URL: URL]) {
        self.files = Dictionary(files.map { ($0.key.absoluteString, $0.value) }) { first, _ in first }
    }

    var refusedRequests: Int {
        refused.withLock { $0 }
    }

    func data(for request: URLRequest) async throws -> OpenCastHTTPResult {
        guard let url = request.url, let file = files[url.absoluteString] else {
            refused.withLock { $0 += 1 }
            throw URLError(.resourceUnavailable)
        }
        let data = try Data(contentsOf: file)
        return OpenCastHTTPResult(
            data: data,
            response: OpenCastHTTPResponse(
                url: url,
                mimeType: "application/rss+xml",
                expectedContentLength: Int64(data.count),
                statusCode: 200,
                headers: [:]
            )
        )
    }
}
#endif
