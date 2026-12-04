import OpenCastTranscription

protocol TranscriptionModelInstalling: Sendable {
    func installedSummary(modelIdentifier: String, version: String) throws -> OpenCastWhisperModelInstalledSummary
    func fetchManifest() async throws -> RemoteWhisperModelManifest
    func install(
        manifest: RemoteWhisperModelManifest,
        modelIdentifier: String,
        version: String,
        progress: OpenCastWhisperModelInstallProgressHandler?
    ) async throws -> OpenCastWhisperModelInstalledSummary
    func deleteInstalledModel(modelIdentifier: String, version: String) throws
    /// The launch removal calls these two off the main actor.
    nonisolated func deleteInstalledModels(modelIdentifier: String) throws
    nonisolated func deleteStagingDirectory() throws
    func deleteAllInstalledModels() throws
}
