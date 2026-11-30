/// Decoding keeps the text; ``builtPolicy()`` parses and checks it, so a block this build refuses
/// hides the builder and leaves the rest of its bundle in force.
public struct PlaylistBuilderPolicyBlock: Sendable, Equatable, Decodable {
    public let policy: String
    public let revision: String
    public let prompt: String
    /// A JSON array, kept as text so the declarations parse as the replay tool parses their file.
    public let tools: String
    /// A JSON object, kept as text.
    public let limits: String
    /// At most one entry per provider: that provider's default.
    public let models: [AnalysisModelEntry]
    public let additionalModels: [AnalysisModelEntry]
    /// Entries of providers this build does not know; they still count toward the entry bound.
    let skippedModelCount: Int

    enum CodingKeys: String, CodingKey {
        case policy
        case revision
        case prompt
        case tools
        case limits
        case models
        case additionalModels = "additional_models"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        policy = try container.decode(String.self, forKey: .policy)
        revision = try container.decode(String.self, forKey: .revision)
        prompt = try container.decode(String.self, forKey: .prompt)
        tools = try container.decode(String.self, forKey: .tools)
        limits = try container.decode(String.self, forKey: .limits)
        let defaults = try container.decode(KnownProviderList<AnalysisModelEntry>.self, forKey: .models)
        let additional = container.contains(.additionalModels)
            ? try container.decode(KnownProviderList<AnalysisModelEntry>.self, forKey: .additionalModels)
            : nil
        models = defaults.items
        additionalModels = additional?.items ?? []
        skippedModelCount = defaults.skippedCount + (additional?.skippedCount ?? 0)
    }

    public func builtPolicy() throws(PlaylistBuilderPolicyRefusal) -> PlaylistBuilderPolicy {
        let path = "features.playlist_builder"
        let texts = [prompt, tools, limits]
        guard (1...64).contains(policy.unicodeScalars.count), (1...64).contains(revision.unicodeScalars.count),
              texts.allSatisfy({ (1...AnalysisPolicyClamp.maximumPromptBytes).contains($0.utf8.count) })
        else {
            throw .text
        }
        let declarations: JSONValue
        let caps: JSONValue
        do throws(JSONParseError) { declarations = try JSONParser.parse(tools) } catch { throw .tools }
        do throws(JSONParseError) { caps = try JSONParser.parse(limits) } catch { throw .limits }
        let built: PlaylistBuilderPolicy
        do throws(PlaylistBuilderPolicyError) {
            built = try PlaylistBuilderPolicy(instruction: prompt, tools: declarations, limits: caps)
        } catch {
            throw error == .tools ? .tools : .limits
        }
        for cap in caps.objectMembers ?? [] {
            guard let range = AnalysisPolicyClamp.bounds["\(path).limits.\(cap.key)"],
                  case .number(let value) = cap.value, range.contains(value.doubleValue)
            else {
                throw .limitBounds
            }
        }
        do throws(AnalysisPolicyRejection) {
            try AnalysisPolicyClamp.validateModels(
                defaults: models,
                additional: additionalModels,
                skipped: skippedModelCount,
                path: path,
                defaultsName: "models"
            )
        } catch {
            throw .models
        }
        guard (models + additionalModels).allSatisfy({
            $0.maxOutputTokens == built.limits.maxOutputTokens && $0.perCallTimeoutSeconds == built.limits.perCallTimeoutSeconds
        }) else {
            throw .models
        }
        return built
    }
}
