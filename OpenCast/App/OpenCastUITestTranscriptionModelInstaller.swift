import Foundation
import OpenCastTranscription

/// `install` must durably mark its model installed: the plan resolver re-checks
/// `installedSummary(modelIdentifier:version:)`, and a fake that still throws there
/// spins the request coordinator on the main actor and hangs the app.
nonisolated final class OpenCastUITestTranscriptionModelInstaller: TranscriptionModelInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var installedModelIdentifiers: Set<String>

    init(installedModels: Set<DownloadableTranscriptionModel>) {
        installedModelIdentifiers = Set(installedModels.map(\.modelIdentifier))
    }

    func installedSummary(modelIdentifier: String, version: String) throws -> OpenCastWhisperModelInstalledSummary {
        guard lock.withLock({ installedModelIdentifiers.contains(modelIdentifier) }),
              let summary = Self.summary(modelIdentifier: modelIdentifier)
        else {
            throw OpenCastTranscriptionError.modelNotInstalled(
                modelIdentifier: modelIdentifier,
                version: version
            )
        }
        return summary
    }

    func fetchManifest() async throws -> RemoteWhisperModelManifest {
        RemoteWhisperModelManifest(
            schemaVersion: 1,
            generatedAt: "2026-06-29T00:00:00Z",
            models: DownloadableTranscriptionModel.allCases.compactMap { model in
                Self.summary(modelIdentifier: model.modelIdentifier).map(Self.remoteModel(summary:))
            }
        )
    }

    func install(
        manifest: RemoteWhisperModelManifest,
        modelIdentifier: String,
        version: String,
        progress: OpenCastWhisperModelInstallProgressHandler?
    ) async throws -> OpenCastWhisperModelInstalledSummary {
        lock.withLock { _ = installedModelIdentifiers.insert(modelIdentifier) }
        return try installedSummary(modelIdentifier: modelIdentifier, version: version)
    }

    func deleteInstalledModel(modelIdentifier: String, version: String) throws {
        lock.withLock { _ = installedModelIdentifiers.remove(modelIdentifier) }
    }

    func deleteInstalledModels(modelIdentifier: String) throws {
        lock.withLock { _ = installedModelIdentifiers.remove(modelIdentifier) }
    }

    func deleteStagingDirectory() throws {}

    func deleteAllInstalledModels() throws {
        lock.withLock { installedModelIdentifiers.removeAll() }
    }

    private static func summary(modelIdentifier: String) -> OpenCastWhisperModelInstalledSummary? {
        switch modelIdentifier {
        case DownloadableTranscriptionModel.whisperTiny.modelIdentifier:
            OpenCastWhisperModelInstalledSummary(
                modelIdentifier: modelIdentifier,
                version: DownloadableTranscriptionModel.whisperTiny.version,
                totalByteCount: 78_900_000,
                treeSHA256: String(repeating: "b", count: 64)
            )
        case DownloadableTranscriptionModel.parakeet.modelIdentifier:
            OpenCastWhisperModelInstalledSummary(
                modelIdentifier: modelIdentifier,
                version: DownloadableTranscriptionModel.parakeet.version,
                totalByteCount: 464_432_547,
                treeSHA256: String(repeating: "e", count: 64)
            )
        default:
            nil
        }
    }

    private static func remoteModel(summary: OpenCastWhisperModelInstalledSummary) -> RemoteWhisperModel {
        RemoteWhisperModel(
            modelID: summary.modelIdentifier,
            version: summary.version,
            modelFolder: "model",
            tokenizerFolder: "tokenizer",
            totalByteCount: summary.totalByteCount,
            treeSHA256: summary.treeSHA256,
            files: []
        )
    }
}
