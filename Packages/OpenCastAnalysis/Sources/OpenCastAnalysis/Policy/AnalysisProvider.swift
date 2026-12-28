public enum AnalysisProvider: String, Sendable, Hashable, CaseIterable, Codable {
    case google
    case openai
    case custom

    public var pinnedHost: String? {
        switch self {
        case .google: "generativelanguage.googleapis.com"
        case .openai: "api.openai.com"
        case .custom: nil
        }
    }

    /// Both request paths name the model as `{model}`, so the entry chosen is the model called.
    public var modelInPath: Bool {
        self == .google
    }

    public var thinkingLevels: Set<String> {
        switch self {
        case .google: ["low", "medium", "high"]
        case .openai, .custom: ["none", "low", "medium", "high"]
        }
    }
}
