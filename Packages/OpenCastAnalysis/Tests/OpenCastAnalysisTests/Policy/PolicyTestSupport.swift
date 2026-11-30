import CryptoKit
import Foundation
@testable import OpenCastAnalysis
import Testing

enum PolicyTestSupport {
    static let repoRoot: URL = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 {
            url.deleteLastPathComponent()
        }
        return url
    }()

    static let gatewayDirectory = repoRoot.appending(path: "Server/ModelGatewayWorker")

    static func gatewayFile(_ relativePath: String) throws -> Data {
        try Data(contentsOf: gatewayDirectory.appending(path: relativePath))
    }

    static let testVerifier = AnalysisPolicySignatureVerifier(
        publicKeyHex: AnalysisPolicyTestFixtures.publicKeyHex,
        keyID: AnalysisPolicyTestFixtures.keyID
    )

    static let appBuild = 301

    static func data(_ fixture: AnalysisPolicyFixture) -> (bundle: Data, signature: Data) {
        (Data(fixture.bundle.utf8), Data(fixture.signature.utf8))
    }

    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "AnalysisPolicyTests-\(UUID().uuidString)")
    }

    /// The baked bundle's bytes with values set. A path names object keys and array indices; a
    /// member that holds JSON as text is edited inside its text.
    static func bakedJSON(setting edits: [(path: [String], value: JSONValue)]) throws -> Data {
        func set(_ node: JSONValue, _ path: ArraySlice<String>, to value: JSONValue) -> JSONValue {
            guard let key = path.first else { return value }
            switch node {
            case .object(var members):
                if let index = members.firstIndex(where: { $0.key == key }) {
                    members[index].value = set(members[index].value, path.dropFirst(), to: value)
                } else if path.count == 1 {
                    members.append(JSONMember(key, value))
                }
                return .object(members)
            case .array(var values):
                guard let index = Int(key), values.indices.contains(index) else { return node }
                values[index] = set(values[index], path.dropFirst(), to: value)
                return .array(values)
            case .string(let text):
                guard let content = try? JSONParser.parse(text) else { return node }
                return .string(JSONWriter.string(set(content, path, to: value)))
            default:
                return node
            }
        }
        var root = try JSONParser.parse(BakedAnalysisPolicy.json)
        for edit in edits {
            root = set(root, edit.path[...], to: edit.value)
        }
        return Data(JSONWriter.string(root).utf8)
    }

    /// Signed with the fixtures' throwaway test key, in the envelope the generator writes.
    static func signedWithTestKey(_ bundle: Data, version: Int) throws -> (bundle: Data, signature: Data) {
        func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        let seed = SHA256.hash(data: Data("opencast analysis policy test key; never a production key".utf8))
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(seed))
        try #require(hex(key.publicKey.rawRepresentation) == AnalysisPolicyTestFixtures.publicKeyHex)
        let envelope = JSONValue.object([
            "schema_version": .integer(1),
            "algorithm": .string("ed25519"),
            "key_id": .string(AnalysisPolicyTestFixtures.keyID),
            "bundle_version": .integer(version),
            "sha256": .string(hex(SHA256.hash(data: bundle))),
            "signature": .string(hex(try key.signature(for: bundle))),
        ])
        return (bundle, Data(JSONWriter.string(envelope).utf8))
    }
}
