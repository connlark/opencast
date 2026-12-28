import Foundation
import Network
import OpenCastAnalysis

public struct CustomAnalysisCapabilities: Sendable, Equatable {
    public var schema: Bool
    public var reasoningEffort: Bool
    public var maxCompletionTokens: Bool

    public init(schema: Bool = true, reasoningEffort: Bool = true, maxCompletionTokens: Bool = false) {
        self.schema = schema
        self.reasoningEffort = reasoningEffort
        self.maxCompletionTokens = maxCompletionTokens
    }
}

public enum CustomAnalysisEndpointError: LocalizedError {
    case invalidBaseURL
    case invalidKey
    case invalidModelID
    case invalidThinking
    case invalidHeaders
    case reservedHeader

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            "Enter an HTTPS base URL without sign-in details, a query or a fragment. HTTP works only with a private address or a .local name."
        case .invalidKey: "Enter a valid API key."
        case .invalidModelID: "Use 1 to 128 letters, numbers or . _ - / : @ for the model name."
        case .invalidThinking: "Choose a thinking level."
        case .invalidHeaders: "Use up to eight headers with different names and nonempty values."
        case .reservedHeader: "That header is reserved. Choose a different name."
        }
    }
}

public struct CustomAnalysisEndpoint: Sendable {
    public static let openRouterBaseURL = "https://openrouter.ai/api/v1"
    public static let runIDPlaceholder = "{run_id}"

    public let baseURL: URL
    public let key: AnalysisProviderKey
    public let modelID: String
    public let thinking: String
    public let headers: [AnalysisHTTPHeader]
    public let denyDataCollection: Bool
    public private(set) var capabilities: CustomAnalysisCapabilities

    public init(
        baseURL: String,
        key: AnalysisProviderKey,
        modelID: String,
        thinking: String = "medium",
        headers: [AnalysisHTTPHeader] = [],
        denyDataCollection: Bool = false,
        capabilities: CustomAnalysisCapabilities = .init()
    ) throws(CustomAnalysisEndpointError) {
        guard let url = Self.validatedBaseURL(baseURL) else { throw .invalidBaseURL }
        guard key.value.utf8.count <= 4096, key.value.utf8.allSatisfy({ (33...126).contains($0) }),
              !key.value.hasPrefix("{")
        else { throw .invalidKey }
        guard (1...128).contains(modelID.utf8.count),
              modelID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-/:@".contains($0)) })
        else { throw .invalidModelID }
        guard AnalysisProvider.custom.thinkingLevels.contains(thinking) else { throw .invalidThinking }
        guard headers.count <= AnalysisPolicyClamp.maximumVersionHeaders else { throw .invalidHeaders }
        var names = Set<String>()
        for header in headers {
            let name = header.name.lowercased()
            guard (1...64).contains(name.utf8.count),
                  name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                  names.insert(name).inserted, (1...1024).contains(header.value.utf8.count),
                  header.value.utf8.allSatisfy({ (32...126).contains($0) }),
                  header.value.first != " ", header.value.last != " "
            else { throw .invalidHeaders }
            guard !Self.reserved.contains(name), !name.hasPrefix("proxy-"), !name.hasPrefix("x-forwarded-") else {
                throw .reservedHeader
            }
        }
        self.baseURL = url
        self.key = key
        self.modelID = modelID
        self.thinking = thinking
        self.headers = headers.map { AnalysisHTTPHeader($0.name, $0.value) }
        self.denyDataCollection = Self.isOpenRouter(url) && denyDataCollection
        self.capabilities = capabilities
    }

    public func with(capabilities: CustomAnalysisCapabilities) -> Self {
        var copy = self
        copy.capabilities = capabilities
        return copy
    }

    public static func isOpenRouter(_ url: URL) -> Bool {
        url.scheme == "https" && url.host()?.lowercased() == "openrouter.ai"
    }

    public var isOpenRouter: Bool { Self.isOpenRouter(baseURL) }

    private static let reserved: Set<String> = [
        "authorization", "x-goog-api-key", "x-api-key", "host", "cookie", "set-cookie", "content-type",
        "content-length", "content-encoding", "content-location", "location", "connection", "keep-alive",
        "te", "trailer", "transfer-encoding", "upgrade", "expect", "forwarded", "user-agent", "accept-encoding",
    ]

    public static func validatedBaseURL(_ text: String) -> URL? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.utf8.count <= 1024, raw.utf8.allSatisfy({ (33...126).contains($0) }),
              !raw.contains(where: { "\\%@?#".contains($0) }),
              var parts = URLComponents(string: raw, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host?.lowercased(), validHost(host),
              !AnalysisProvider.allCases.contains(where: { $0.pinnedHost == host }),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || AnalysisProviderURLs.isSafePath(parts.path),
              scheme == "https" || homeAddress(host)
        else { return nil }
        if let port = parts.port, !(1...65535).contains(port) { return nil }
        let origin = scheme + "://" + host + (parts.port.map { ":\($0)" } ?? "")
        guard raw.dropLast(parts.path.utf8.count).lowercased() == origin else { return nil }
        parts.scheme = scheme
        parts.host = host
        if parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.url
    }

    private static func validHost(_ host: String) -> Bool {
        if host.hasPrefix("["), host.hasSuffix("]") {
            return IPv6Address(String(host.dropFirst().dropLast())) != nil
        }
        return (1...253).contains(host.utf8.count)
            && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                    && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
            }
    }

    private static func homeAddress(_ host: String) -> Bool {
        if host.hasSuffix(".local") { return true }
        if host.hasPrefix("["), let address = IPv6Address(String(host.dropFirst().dropLast())) {
            return address.rawValue[0] & 0xFE == 0xFC
        }
        guard let bytes = IPv4Address(host)?.rawValue, bytes.map(String.init).joined(separator: ".") == host else { return false }
        switch (bytes[0], bytes[1]) {
        case (10, _), (172, 16...31), (192, 168), (100, 64...127): return true
        default: return false
        }
    }

    public func adDetection(in snapshot: AnalysisPolicySnapshot) -> AdDetectionAnalysisPolicy? {
        guard var model = snapshot.customModel(for: .adDetection) else { return nil }
        model.thinking = thinking
        var settings = snapshot.bundle.features.adDetection
        settings.window.maxInFlight = 1
        return AdDetectionAnalysisPolicy(
            bundleVersion: snapshot.bundle.bundleVersion, source: snapshot.source,
            settings: settings, model: model, executionBudget: .trial
        )
    }

    public func chaptersSummary(in snapshot: AnalysisPolicySnapshot) -> ChaptersSummaryAnalysisPolicy? {
        guard var model = snapshot.customModel(for: .chaptersSummary) else { return nil }
        model.thinking = thinking
        return ChaptersSummaryAnalysisPolicy(
            bundleVersion: snapshot.bundle.bundleVersion, source: snapshot.source,
            settings: snapshot.bundle.features.chaptersSummary, model: model
        )
    }
}

extension CustomAnalysisEndpoint: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "CustomAnalysisEndpoint(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
