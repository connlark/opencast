import Foundation

public struct OpenCastParakeetModel: Sendable, Equatable {
    public var modelIdentifier: String
    public var version: String
    public var jointName: String
    public var wordStartMarker: String
    public var blankTokenID: Int
    public var windowSampleCount: Int
    public var languageCodes: [String]

    public static let v2 = OpenCastParakeetModel(
        modelIdentifier: "parakeet-tdt-0.6b-v2",
        version: "20250925_464MB-v1",
        jointName: "JointDecision",
        wordStartMarker: "\u{2581}",
        blankTokenID: 1024,
        windowSampleCount: 240_000,
        languageCodes: ["en"]
    )

    private static let all: [OpenCastParakeetModel] = [.v2]

    public init?(modelIdentifier: String) {
        guard let model = Self.all.first(where: { $0.modelIdentifier == modelIdentifier }) else {
            return nil
        }
        self = model
    }

    init(
        modelIdentifier: String,
        version: String,
        jointName: String,
        wordStartMarker: String,
        blankTokenID: Int,
        windowSampleCount: Int,
        languageCodes: [String]
    ) {
        self.modelIdentifier = modelIdentifier
        self.version = version
        self.jointName = jointName
        self.wordStartMarker = wordStartMarker
        self.blankTokenID = blankTokenID
        self.windowSampleCount = windowSampleCount
        self.languageCodes = languageCodes
    }

    public func transcribes(languageCode: String) -> Bool {
        guard let primarySubtag = languageCode.split(whereSeparator: { $0 == "-" || $0 == "_" }).first else {
            return false
        }
        return languageCodes.contains(primarySubtag.lowercased())
    }
}
