import Foundation

public struct DownloadedWhisperModelLocator: OpenCastWhisperModelLocating {
    public var modelIdentifier: String
    public var version: String
    public var installStore: OpenCastWhisperModelInstallStore

    public init(
        modelIdentifier: String,
        version: String,
        installStore: OpenCastWhisperModelInstallStore = OpenCastWhisperModelInstallStore()
    ) {
        self.modelIdentifier = modelIdentifier
        self.version = version
        self.installStore = installStore
    }

    public init(
        model: OpenCastWhisperModel = .largeV3,
        version: String? = nil,
        installStore: OpenCastWhisperModelInstallStore = OpenCastWhisperModelInstallStore()
    ) {
        self.init(
            modelIdentifier: model.rawValue,
            version: version ?? model.defaultRemoteVersion,
            installStore: installStore
        )
    }

    public func modelLocation() throws -> OpenCastWhisperModelLocation {
        guard !version.isEmpty else {
            throw OpenCastTranscriptionError.invalidRemoteManifest(
                "\(modelIdentifier) version must not be empty"
            )
        }
        return try installStore.installedLocation(
            modelIdentifier: modelIdentifier,
            version: version
        )
    }
}
