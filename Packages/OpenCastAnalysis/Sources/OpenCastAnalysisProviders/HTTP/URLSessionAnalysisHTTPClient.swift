import Foundation
import Network

public struct URLSessionAnalysisHTTPClient: AnalysisHTTPClient {
    public let session: URLSession

    public init(session: URLSession = URLSessionAnalysisHTTPClient.makeSession()) {
        self.session = session
    }

    public static func makeSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
        URLSession(configuration: configuration(protocolClasses: protocolClasses))
    }

    private static func configuration(protocolClasses: [AnyClass]?) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        if let protocolClasses {
            configuration.protocolClasses = protocolClasses
        }
        return configuration
    }

    public func send(
        _ request: AnalysisHTTPRequest,
        timeoutSeconds: Double,
        maximumBodyBytes: Int
    ) async throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse {
        let limit = AnalysisProviderLimits.waitSeconds(timeoutSeconds)
        guard limit > 0 else { throw .timeout }
        var urlRequest = URLRequest(
            url: request.url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: limit
        )
        urlRequest.httpMethod = request.method
        urlRequest.httpShouldHandleCookies = false
        for header in request.headers {
            urlRequest.setValue(header.value, forHTTPHeaderField: header.name)
        }
        urlRequest.httpBody = request.body
        let session: URLSession
        if request.connectivity != .standard {
            let configuration = Self.configuration(protocolClasses: self.session.configuration.protocolClasses)
            configuration.waitsForConnectivity = request.connectivity == .probe
            configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
            if request.url.scheme == "http" { configuration.connectionProxyDictionary = [:] }
            session = URLSession(configuration: configuration)
        } else {
            session = self.session
        }
        defer { if request.connectivity != .standard { session.invalidateAndCancel() } }
        let prepared = urlRequest
        do {
            // `timeoutInterval` is only an idle timeout; the sleep enforces the overall deadline.
            return try await withThrowingTaskGroup(of: AnalysisHTTPResponse?.self) { group in
                group.addTask {
                    try await Self.exchange(session, prepared, maximumBodyBytes: maximumBodyBytes)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(limit))
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let response = first else {
                    throw AnalysisHTTPFailure.timeout
                }
                return response
            }
        } catch let failure as AnalysisHTTPFailure {
            if failure == .timeout, request.connectivity == .probe, await Self.localNetworkDenied(request.url) {
                throw .localNetworkDenied
            }
            throw failure
        } catch let error as URLError {
            if request.connectivity != .standard,
               [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut].contains(error.code),
               await Self.localNetworkDenied(request.url) {
                throw .localNetworkDenied
            }
            throw error.code == .timedOut ? .timeout : .network
        } catch {
            throw .network
        }
    }

    // URLError has no local permission reason. Only a path to this destination can distinguish denial.
    private static func localNetworkDenied(_ url: URL) async -> Bool {
        guard !Task.isCancelled, let host = url.host(), let port = UInt16(exactly: url.port ?? (url.scheme == "https" ? 443 : 80)),
              let target = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: .init(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))), port: target, using: .tcp)
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready, .waiting, .failed, .cancelled:
                continuation.yield(connection?.currentPath?.unsatisfiedReason == .localNetworkDenied)
                continuation.finish()
            default: break
            }
        }
        connection.start(queue: .global())
        defer { connection.cancel() }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await denied in stream { return denied }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }

    private static func exchange(
        _ session: URLSession,
        _ request: URLRequest,
        maximumBodyBytes: Int
    ) async throws -> AnalysisHTTPResponse {
        let (bytes, response) = try await session.bytes(for: request, delegate: RedirectRefusal())
        guard let http = response as? HTTPURLResponse else { throw AnalysisHTTPFailure.network }
        if http.expectedContentLength > Int64(maximumBodyBytes) {
            throw AnalysisHTTPFailure.oversizedBody
        }
        var body = Data()
        for try await byte in bytes {
            guard body.count < maximumBodyBytes else { throw AnalysisHTTPFailure.oversizedBody }
            body.append(byte)
        }
        return AnalysisHTTPResponse(
            status: http.statusCode,
            retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
            contentType: http.value(forHTTPHeaderField: "Content-Type"),
            body: body
        )
    }
}

/// A redirect would carry the key's header to another host, so the 3xx comes back as is.
/// Completion-handler form: Swift 6.4's SILGen crashes on the async form in this package.
private final class RedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
