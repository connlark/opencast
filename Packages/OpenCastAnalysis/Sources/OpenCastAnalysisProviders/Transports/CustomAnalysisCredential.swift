import Foundation
import OpenCastAnalysis

extension CustomAnalysisEndpoint {
    var secrets: [String] {
        [key.value, baseURL.absoluteString] + headers.map(\.value)
    }

    public var credential: AnalysisProviderKey {
        let value = JSONValue.object([
            "version": .integer(1),
            "baseURL": .string(baseURL.absoluteString),
            "key": .string(key.value),
            "model": .string(modelID),
            "thinking": .string(thinking),
            "headers": .object(headers.map { JSONMember($0.name, .string($0.value)) }),
            "denyDataCollection": .bool(denyDataCollection),
            "schema": .bool(capabilities.schema),
            "reasoningEffort": .bool(capabilities.reasoningEffort),
            "maxCompletionTokens": .bool(capabilities.maxCompletionTokens),
        ])
        return AnalysisProviderKey(serializedCredential: JSONWriter.string(value))
    }
}

extension AnalysisProviderKey {
    public var customEndpoint: CustomAnalysisEndpoint? {
        guard value.hasPrefix("{"), value.utf8.count <= 32_768,
              case .value(let json) = BoundedJSON.parse(value, maximumDepth: 2),
              json["version"] == .integer(1),
              let baseURL = json["baseURL"]?.stringValue,
              let key = json["key"]?.stringValue.flatMap(AnalysisProviderKey.init),
              let modelID = json["model"]?.stringValue,
              let thinking = json["thinking"]?.stringValue,
              let fields = json["headers"]?.objectMembers,
              case .bool(let denyDataCollection) = json["denyDataCollection"],
              case .bool(let schema) = json["schema"],
              case .bool(let reasoning) = json["reasoningEffort"],
              case .bool(let cap) = json["maxCompletionTokens"]
        else { return nil }
        let headers = fields.compactMap { field in
            field.value.stringValue.map { AnalysisHTTPHeader(field.key, $0) }
        }
        guard let endpoint = try? CustomAnalysisEndpoint(
            baseURL: baseURL,
            key: key,
            modelID: modelID,
            thinking: thinking,
            headers: headers,
            denyDataCollection: denyDataCollection,
            capabilities: .init(schema: schema, reasoningEffort: reasoning, maxCompletionTokens: cap)
        ), endpoint.credential.value.utf8.elementsEqual(value.utf8) else { return nil }
        return endpoint
    }
}
