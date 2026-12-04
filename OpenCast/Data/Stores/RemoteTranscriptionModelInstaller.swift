import OpenCastTranscription

nonisolated struct RemoteTranscriptionModelInstaller: TranscriptionModelInstalling {
    var installer: OpenCastWhisperModelInstaller
    var installStore: OpenCastWhisperModelInstallStore

    init(
        installer: OpenCastWhisperModelInstaller = OpenCastWhisperModelInstaller(),
        installStore: OpenCastWhisperModelInstallStore = OpenCastWhisperModelInstallStore()
    ) {
        self.installer = installer
        self.installStore = installStore
    }

    func installedSummary(modelIdentifier: String, version: String) throws -> OpenCastWhisperModelInstalledSummary {
        try installStore.installedSummary(modelIdentifier: modelIdentifier, version: version)
    }

    func fetchManifest() async throws -> RemoteWhisperModelManifest {
        try await installer.fetchManifest()
    }

    func install(
        manifest: RemoteWhisperModelManifest,
        modelIdentifier: String,
        version: String,
        progress: OpenCastWhisperModelInstallProgressHandler?
    ) async throws -> OpenCastWhisperModelInstalledSummary {
        _ = try await installer.install(
            manifest: manifest,
            modelIdentifier: modelIdentifier,
            version: version,
            progress: progress
        )
        return try installedSummary(modelIdentifier: modelIdentifier, version: version)
    }

    func deleteInstalledModel(modelIdentifier: String, version: String) throws {
        try installStore.deleteInstalledModel(modelIdentifier: modelIdentifier, version: version)
    }

    func deleteInstalledModels(modelIdentifier: String) throws {
        try installStore.deleteInstalledModels(modelIdentifier: modelIdentifier)
    }

    func deleteStagingDirectory() throws {
        try installStore.deleteStagingDirectory()
    }

    func deleteAllInstalledModels() throws {
        try installStore.deleteAllInstalledModels()
    }
}
