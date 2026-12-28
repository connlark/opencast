import Foundation

/// Decoding proves nothing: use a bundle only after `AnalysisPolicyValidator` accepts it.
public struct AnalysisPolicyBundle: Sendable, Equatable, Decodable {
    public struct Features: Sendable, Equatable, Decodable {
        public var adDetection: AdDetectionPolicy
        public var chaptersSummary: ChaptersSummaryPolicy
        /// `nil` when the bundle has none, or when its shape did not decode and
        /// `playlistBuilderRefusal` is set; the rest of the bundle stands either way.
        public var playlistBuilder: PlaylistBuilderPolicyBlock?
        public var playlistBuilderRefusal: PlaylistBuilderPolicyRefusal?

        enum CodingKeys: String, CodingKey {
            case adDetection = "ad_detection"
            case chaptersSummary = "chapters_summary"
            case playlistBuilder = "playlist_builder"
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            adDetection = try container.decode(AdDetectionPolicy.self, forKey: .adDetection)
            chaptersSummary = try container.decode(ChaptersSummaryPolicy.self, forKey: .chaptersSummary)
            let present = container.contains(.playlistBuilder)
            playlistBuilder = present ? try? container.decode(PlaylistBuilderPolicyBlock.self, forKey: .playlistBuilder) : nil
            playlistBuilderRefusal = present && playlistBuilder == nil ? .malformed : nil
        }
    }

    public var schemaVersion: Int
    /// Monotonic content version; the app never moves to a lower one.
    public var bundleVersion: Int
    public var generatedAt: Date
    /// Lowest `CFBundleVersion` that may use this bundle.
    public var minAppBuild: Int
    public var features: Features
    public var providers: [AnalysisProvider: AnalysisProviderEndpoint]
    public var trial: AnalysisTrialPolicy
    public var notice: AnalysisNoticePolicy?
    /// Display order.
    public var modelCards: [AnalysisModelCard]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case bundleVersion = "bundle_version"
        case generatedAt = "generated_at"
        case minAppBuild = "min_app_build"
        case features
        case providers
        case trial
        case notice
        case modelCards = "model_cards"
    }

    private struct ProviderKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        bundleVersion = try container.decode(Int.self, forKey: .bundleVersion)
        generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        minAppBuild = try container.decode(Int.self, forKey: .minAppBuild)
        features = try container.decode(Features.self, forKey: .features)
        let providerContainer = try container.nestedContainer(keyedBy: ProviderKey.self, forKey: .providers)
        var providers: [AnalysisProvider: AnalysisProviderEndpoint] = [:]
        for provider in AnalysisProvider.allCases {
            let key = ProviderKey(stringValue: provider.rawValue)
            if provider == .custom, providerContainer.contains(key) {
                throw DecodingError.dataCorruptedError(forKey: key, in: providerContainer, debugDescription: "Custom endpoints are local")
            }
            providers[provider] = try providerContainer.decodeIfPresent(AnalysisProviderEndpoint.self, forKey: key)
        }
        self.providers = providers
        trial = try container.decode(AnalysisTrialPolicy.self, forKey: .trial)
        notice = try container.decodeIfPresent(AnalysisNoticePolicy.self, forKey: .notice)
        modelCards = container.contains(.modelCards)
            ? try container.decode(KnownProviderList<AnalysisModelCard>.self, forKey: .modelCards).items
            : []
    }

    public static func decode(_ data: Data) throws -> AnalysisPolicyBundle {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            guard let date = AnalysisPolicyTimestamp.date(from: value) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "not a canonical UTC timestamp"
                )
            }
            return date
        }
        return try decoder.decode(AnalysisPolicyBundle.self, from: data)
    }
}
