import Foundation
import OpenCastAnalysisProviders

nonisolated struct CustomEndpointDraft: Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let thinkingLevels: [(value: String, title: LocalizedStringResource)] = [
        ("none", "None"),
        ("low", "Low"),
        ("medium", "Medium"),
        ("high", "High")
    ]

    struct Header: Identifiable, Equatable {
        let id = UUID()
        var name = ""
        var value = AnalysisKeyDraft()
    }

    var baseURL = "" {
        didSet {
            guard oldValue != baseURL else { return }
            key = AnalysisKeyDraft()
            canReuseSavedKey = false
            for index in headers.indices {
                headers[index].value = AnalysisKeyDraft()
            }
            denyDataCollection = false
        }
    }
    var key = AnalysisKeyDraft()
    var model = ""
    var thinking = "medium"
    var headers: [Header] = []
    var denyDataCollection = false
    private(set) var canReuseSavedKey = false

    init(saved: CustomAnalysisEndpoint? = nil) {
        guard let saved else { return }
        baseURL = saved.baseURL.absoluteString
        model = saved.modelID
        thinking = saved.thinking
        headers = saved.headers.map { Header(name: $0.name, value: AnalysisKeyDraft(text: $0.value)) }
        denyDataCollection = saved.denyDataCollection
        canReuseSavedKey = true
    }

    var address: URL? { CustomAnalysisEndpoint.validatedBaseURL(baseURL) }
    var usesHTTP: Bool { address?.scheme == "http" }
    var isOpenRouter: Bool { address.map(CustomAnalysisEndpoint.isOpenRouter) == true }

    func endpoint(reusing saved: CustomAnalysisEndpoint?) throws(CustomAnalysisEndpointError) -> CustomAnalysisEndpoint {
        let candidate = canReuseSavedKey && key.text.isEmpty && saved?.baseURL == address
            ? saved?.key : AnalysisProviderKey(key.text)
        guard let candidate else { throw .invalidKey }
        return try CustomAnalysisEndpoint(
            baseURL: baseURL,
            key: candidate,
            modelID: model.trimmingCharacters(in: .whitespacesAndNewlines),
            thinking: thinking,
            headers: headers.map { AnalysisHTTPHeader($0.name, $0.value.text) },
            denyDataCollection: denyDataCollection
        )
    }

    var description: String { "CustomEndpointDraft(<redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}
