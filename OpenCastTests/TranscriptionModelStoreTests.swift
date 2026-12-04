import Foundation
import OpenCastTranscription
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Transcription model store")
struct TranscriptionModelStoreTests {
    @Test("Default model choice is fast tiny and stored explicit choice is respected")
    func defaultChoiceIsFastTinyAndStoredChoiceWins() throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let defaultStore = TranscriptionModelStore(installer: FakeTranscriptionModelInstaller(isInstalled: false))

        defaultStore.load(modelContext: context)

        #expect(TranscriptionModelChoice.defaultChoice == .fastTinyEnglish)
        #expect(defaultStore.selectedChoice == .fastTinyEnglish)
        try defaultStore.setSelectedChoice(.accurateParakeet, modelContext: context)

        let reloadedStore = TranscriptionModelStore(installer: FakeTranscriptionModelInstaller(isInstalled: false))
        reloadedStore.load(modelContext: context)

        #expect(reloadedStore.selectedChoice == .accurateParakeet)
    }

    @Test("A stored large-v3 choice loads as Fast")
    func storedLargeV3ChoiceLoadsAsFast() throws {
        let context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
        try LocalPreferenceRecord.upsert(
            key: TranscriptionModelStore.modelChoicePreferenceKey,
            value: "accurateLargeV3",
            modelContext: context
        )
        try context.save()
        let store = TranscriptionModelStore(installer: FakeTranscriptionModelInstaller(isInstalled: false))

        store.load(modelContext: context)

        #expect(store.selectedChoice == .fastTinyEnglish)
    }

    @Test("Loading removes large-v3 and the staging folder and keeps tiny installed")
    func loadingRemovesLargeV3AndStaging() async throws {
        let root = try makeTemporaryDirectory()
        try writeInstalledModel("openai_whisper-tiny.en", version: "20260712_49MB-v3-w8", in: root)
        try writeInstalledModel("openai_whisper-large-v3-v20240930_626MB", version: "20240930_626MB-v1", in: root)
        try FileManager.default.createDirectory(
            at: root.appending(path: ".staging/interrupted-download"),
            withIntermediateDirectories: true
        )
        let store = TranscriptionModelStore(installer: remoteInstaller(root: root))

        store.load(modelContext: ModelContext(try OpenCastModelContainerFactory.make(inMemory: true)))

        #expect(store.state(for: .whisperTiny).installedSummary?.modelIdentifier == "openai_whisper-tiny.en")
        #expect(await waitUntil { contents(of: root) == ["openai_whisper-tiny.en"] })
    }

    @Test(
        "An install or a delete asked for during the launch removal starts only after it ends",
        arguments: [
            (OperationDuringLaunchRemoval.install, ["launch removal", "install"]),
            (.deleteModel, ["launch removal", "delete model"]),
            (.deleteEveryModel, ["launch removal", "delete every model"]),
        ]
    )
    func operationsWaitForTheLaunchRemoval(
        operation: OperationDuringLaunchRemoval,
        expectedEvents: [String]
    ) async throws {
        let installer = HeldLaunchRemovalModelInstaller()
        let store = TranscriptionModelStore(installer: installer)
        store.load(modelContext: ModelContext(try OpenCastModelContainerFactory.make(inMemory: true)))
        #expect(await waitUntil { installer.hasStartedRemoval })

        switch operation {
        case .install:
            #expect(store.install(.parakeet))
        case .deleteModel:
            store.deleteInstalledModel(.parakeet)
        case .deleteEveryModel:
            Task { try? await store.deleteAllInstalledModels() }
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        installer.releaseRemoval()

        #expect(await waitUntil { installer.events.count == 2 })
        #expect(installer.events == expectedEvents)
    }

    @Test("An install asked for before the store loads starts the launch removal and starts only after it ends")
    func anInstallBeforeLoadStartsTheLaunchRemovalAndWaitsForIt() async throws {
        let installer = HeldLaunchRemovalModelInstaller()
        let store = TranscriptionModelStore(installer: installer)

        #expect(store.install(.parakeet))
        #expect(await waitUntil { installer.hasStartedRemoval })
        store.load(modelContext: ModelContext(try OpenCastModelContainerFactory.make(inMemory: true)))
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(installer.events.isEmpty)
        installer.releaseRemoval()

        #expect(await waitUntil { installer.events.count == 2 })
        #expect(installer.events == ["launch removal", "install"])
    }

    @Test("Deleting every model empties the models root")
    func deletingEveryModelEmptiesTheRoot() async throws {
        let root = try makeTemporaryDirectory()
        try writeInstalledModel("openai_whisper-tiny.en", version: "20260712_49MB-v3-w8", in: root)
        try writeInstalledModel("parakeet-tdt-0.6b-v2", version: "20250925_464MB-v1", in: root)
        let store = TranscriptionModelStore(installer: remoteInstaller(root: root))
        store.loadLocalStatus()

        try await store.deleteAllInstalledModels()

        #expect(contents(of: root) == [])
        #expect(store.state(for: .parakeet) == .notInstalled)
    }

    @Test("Deleting every model during an install leaves the root empty once that install has ended")
    func deletingEveryModelWaitsForAnInstallToEnd() async throws {
        let root = try makeTemporaryDirectory()
        let installer = LateFinishingModelInstaller(rootDirectory: root)
        let store = TranscriptionModelStore(installer: installer)
        #expect(store.install(.parakeet))
        #expect(await waitUntil { installer.hasStartedInstall })

        let deletion = Task { try await store.deleteAllInstalledModels() }
        #expect(await waitUntil { installer.wasCancelled })
        await installer.finish.release()
        try await deletion.value
        #expect(await waitUntil { installer.hasFinishedInstall })

        #expect(contents(of: root) == [])
    }

    @Test("Install progress updates state and finishes installed")
    func installProgressUpdatesStateAndFinishesInstalled() async {
        let installer = FakeTranscriptionModelInstaller(isInstalled: false)
        let store = TranscriptionModelStore(installer: installer)

        #expect(store.install(.whisperTiny))

        #expect(await waitUntil {
            if case .installing(let progress) = store.state(for: .whisperTiny) {
                progress.totalByteCount == 10
            } else {
                false
            }
        })
        #expect(await waitUntil {
            if case .installed(let summary) = store.state(for: .whisperTiny) {
                summary.treeSHA256 == installer.summary.treeSHA256
            } else {
                false
            }
        })
    }

    @Test("Cancelling install clears ownership and ignores late progress before retry")
    func cancelledInstallCanRetry() async {
        let installer = FakeTranscriptionModelInstaller(isInstalled: false)
        installer.installDelay = .seconds(60)
        let store = TranscriptionModelStore(installer: installer)
        #expect(store.install(.whisperTiny))
        #expect(await waitUntil { installer.installRequestCount == 1 })
        store.cancelInstall(.whisperTiny)
        #expect(await waitUntil { store.state(for: .whisperTiny) == .notInstalled })
        #expect(installer.emitLateProgress())
        #expect(await waitUntil { installer.lateProgressDeliveryAcknowledged })
        #expect(store.state(for: .whisperTiny) == .notInstalled)

        installer.installDelay = .milliseconds(40)
        #expect(store.install(.whisperTiny))
        #expect(await waitUntil { installer.isInstalled })
        #expect(installer.installRequestCount == 2)
    }

    @Test("A finite install owns its store until completion then releases it")
    func installOwnsStoreUntilCompletion() async {
        let installer = FakeTranscriptionModelInstaller(isInstalled: false)
        var store: TranscriptionModelStore? = TranscriptionModelStore(installer: installer)
        weak let releasedStore = store
        #expect(store?.install(.whisperTiny) == true)
        store = nil
        #expect(releasedStore != nil)
        #expect(await waitUntil { releasedStore == nil })
        #expect(installer.isInstalled)
        #expect(installer.emitLateProgress())
    }

    @Test("Only the same model's running operation refuses an install")
    func onlyTheSameModelsOperationRefusesAnInstall() async {
        let installer = FakeTranscriptionModelInstaller(isInstalled: false)
        let store = TranscriptionModelStore(installer: installer)

        #expect(store.install(.whisperTiny))
        #expect(!store.install(.whisperTiny))
        #expect(store.install(.parakeet))

        #expect(await waitUntil {
            if case .installed = store.state(for: .whisperTiny) {
                true
            } else {
                false
            }
        })
        #expect(installer.installRequestCount == 1)
    }

    @Test("Installing fast model uses tiny remote release")
    func installingFastModelUsesTinyRemoteRelease() async throws {
        let summary = OpenCastWhisperModelInstalledSummary(
            modelIdentifier: OpenCastWhisperModel.tinyEnglish.rawValue,
            version: OpenCastWhisperModel.tinyEnglish.defaultRemoteVersion,
            totalByteCount: 10,
            treeSHA256: String(repeating: "c", count: 64)
        )
        let installer = FakeTranscriptionModelInstaller(isInstalled: false, summary: summary)
        let store = TranscriptionModelStore(installer: installer)

        #expect(store.install(.whisperTiny))

        #expect(await waitUntil {
            if case .installed(let installedSummary) = store.state(for: .whisperTiny) {
                installedSummary.modelIdentifier == OpenCastWhisperModel.tinyEnglish.rawValue
            } else {
                false
            }
        })
        #expect(installer.requestedInstallModelIdentifier == OpenCastWhisperModel.tinyEnglish.rawValue)
        #expect(installer.requestedInstallVersion == OpenCastWhisperModel.tinyEnglish.defaultRemoteVersion)
    }

    @Test("Manifest mismatch reports repair")
    func manifestMismatchReportsRepair() async {
        let installed = OpenCastWhisperModelInstalledSummary(
            modelIdentifier: OpenCastWhisperModel.tinyEnglish.rawValue,
            version: OpenCastWhisperModel.tinyEnglish.defaultRemoteVersion,
            totalByteCount: 10,
            treeSHA256: String(repeating: "1", count: 64)
        )
        let remote = OpenCastWhisperModelInstalledSummary(
            modelIdentifier: installed.modelIdentifier,
            version: installed.version,
            totalByteCount: installed.totalByteCount,
            treeSHA256: String(repeating: "2", count: 64)
        )
        let store = TranscriptionModelStore(installer: FakeTranscriptionModelInstaller(
            isInstalled: true,
            summary: installed,
            manifestSummary: remote
        ))

        store.checkRemoteManifest(.whisperTiny)

        #expect(await waitUntil {
            if case .repairAvailable(let summary) = store.state(for: .whisperTiny) {
                summary.treeSHA256 == installed.treeSHA256
            } else {
                false
            }
        })
    }

    @Test("A manifest check that fails leaves an installed model installed in memory")
    func failedCheckLeavesTheModelInstalledInMemory() async {
        let store = TranscriptionModelStore(installer: FakeTranscriptionModelInstaller(
            isInstalled: true,
            summary: OpenCastWhisperModelInstalledSummary(
                modelIdentifier: "parakeet-tdt-0.6b-v2",
                version: "20250925_464MB-v1",
                totalByteCount: 10,
                treeSHA256: String(repeating: "e", count: 64)
            ),
            manifestSummary: OpenCastWhisperModelInstalledSummary(
                modelIdentifier: "openai_whisper-tiny.en",
                version: "20260712_49MB-v3-w8",
                totalByteCount: 10,
                treeSHA256: String(repeating: "a", count: 64)
            )
        ))
        store.loadLocalStatus()

        store.checkRemoteManifest(.parakeet)

        #expect(await waitUntil {
            if case .failed = store.state(for: .parakeet) {
                true
            } else {
                false
            }
        })
        #expect(store.isKnownInstalled(.parakeet))
    }

    @Test("A throwing delete leaves failed, not a stranded deleting spinner")
    func throwingDeleteLeavesFailedState() async {
        let installer = FakeTranscriptionModelInstaller(isInstalled: true)
        installer.deleteError = CocoaError(.fileWriteNoPermission)
        let store = TranscriptionModelStore(installer: installer)
        store.loadLocalStatus()

        store.deleteInstalledModel(.whisperTiny)

        #expect(await waitUntil {
            if case .failed = store.state(for: .whisperTiny) {
                true
            } else {
                false
            }
        })
    }

    @Test("A throwing delete of every model rethrows and leaves failed, not deleting")
    func throwingDeleteOfEveryModelRethrowsAndLeavesFailedState() async {
        let installer = FakeTranscriptionModelInstaller(isInstalled: true)
        installer.deleteError = CocoaError(.fileWriteNoPermission)
        let store = TranscriptionModelStore(installer: installer)
        store.loadLocalStatus()

        await #expect(throws: CocoaError.self) {
            try await store.deleteAllInstalledModels()
        }
        guard case .failed = store.state(for: .whisperTiny) else {
            Issue.record("Expected failed state, got \(store.state(for: .whisperTiny))")
            return
        }
    }

    private func remoteInstaller(root: URL) -> RemoteTranscriptionModelInstaller {
        let installStore = OpenCastWhisperModelInstallStore(rootDirectory: root)
        return RemoteTranscriptionModelInstaller(
            installer: OpenCastWhisperModelInstaller(installStore: installStore),
            installStore: installStore
        )
    }

    private func contents(of directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "OpenCastTranscriptionModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private final class FakeTranscriptionModelInstaller: TranscriptionModelInstalling, @unchecked Sendable {
    var isInstalled: Bool
    var deleteError: Error?
    let summary: OpenCastWhisperModelInstalledSummary
    let manifestSummary: OpenCastWhisperModelInstalledSummary
    var installRequestCount = 0
    var installDelay: Duration = .milliseconds(40)
    var requestedInstallModelIdentifier: String?
    var requestedInstallVersion: String?
    private(set) var lateProgressDeliveryAcknowledged = false
    private var installProgress: OpenCastWhisperModelInstallProgressHandler?

    init(
        isInstalled: Bool,
        summary: OpenCastWhisperModelInstalledSummary = OpenCastWhisperModelInstalledSummary(
            modelIdentifier: OpenCastWhisperModel.tinyEnglish.rawValue,
            version: OpenCastWhisperModel.tinyEnglish.defaultRemoteVersion,
            totalByteCount: 10,
            treeSHA256: String(repeating: "a", count: 64)
        ),
        manifestSummary: OpenCastWhisperModelInstalledSummary? = nil
    ) {
        self.isInstalled = isInstalled
        self.summary = summary
        self.manifestSummary = manifestSummary ?? summary
    }

    func installedSummary(modelIdentifier: String, version: String) throws -> OpenCastWhisperModelInstalledSummary {
        guard isInstalled,
              summary.modelIdentifier == modelIdentifier,
              summary.version == version else {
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
            models: [remoteModel(summary: manifestSummary)]
        )
    }

    func install(
        manifest: RemoteWhisperModelManifest,
        modelIdentifier: String,
        version: String,
        progress: OpenCastWhisperModelInstallProgressHandler?
    ) async throws -> OpenCastWhisperModelInstalledSummary {
        installRequestCount += 1
        requestedInstallModelIdentifier = modelIdentifier
        requestedInstallVersion = version
        installProgress = progress
        progress?(OpenCastWhisperModelInstallProgress(
            modelIdentifier: summary.modelIdentifier,
            version: summary.version,
            completedFileCount: 1,
            totalFileCount: 2,
            completedByteCount: 5,
            totalByteCount: 10,
            currentFilePath: "model/config.json"
        ))
        try await Task.sleep(for: installDelay)
        isInstalled = true
        return summary
    }

    func emitLateProgress() -> Bool {
        guard let installProgress else {
            return false
        }

        installProgress(OpenCastWhisperModelInstallProgress(
            modelIdentifier: summary.modelIdentifier,
            version: summary.version,
            completedFileCount: 1,
            totalFileCount: 2,
            completedByteCount: 6,
            totalByteCount: 10,
            currentFilePath: "model/late.bin"
        ))
        Task { @MainActor [weak self] in
            self?.lateProgressDeliveryAcknowledged = true
        }
        return true
    }

    func deleteInstalledModel(modelIdentifier: String, version: String) throws {
        if let deleteError {
            throw deleteError
        }
        isInstalled = false
    }

    nonisolated func deleteInstalledModels(modelIdentifier: String) throws {}

    nonisolated func deleteStagingDirectory() throws {}

    func deleteAllInstalledModels() throws {
        if let deleteError {
            throw deleteError
        }
        isInstalled = false
    }

    private func remoteModel(summary: OpenCastWhisperModelInstalledSummary) -> RemoteWhisperModel {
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

nonisolated private func writeInstalledModel(_ modelIdentifier: String, version: String, in rootDirectory: URL) throws {
    let installDirectory = rootDirectory.appending(path: modelIdentifier).appending(path: version)
    try FileManager.default.createDirectory(
        at: installDirectory.appending(path: "model"),
        withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
        at: installDirectory.appending(path: "tokenizer"),
        withIntermediateDirectories: true
    )
    try Data("weights".utf8).write(to: installDirectory.appending(path: "model/weights.bin"))
    try Data("{}".utf8).write(to: installDirectory.appending(path: "tokenizer/vocab.json"))
    let receipt = """
        {"schema_version":1,"model_id":"\(modelIdentifier)","version":"\(version)",\
        "tree_sha256":"\(String(repeating: "b", count: 64))","total_byte_count":9,"files":[\
        {"path":"model/weights.bin","byte_count":7,"sha256":"\(String(repeating: "a", count: 64))"},\
        {"path":"tokenizer/vocab.json","byte_count":2,"sha256":"\(String(repeating: "c", count: 64))"}]}
        """
    try Data(receipt.utf8).write(to: installDirectory.appending(path: ".opencast-install.json"))
}

enum OperationDuringLaunchRemoval: Sendable {
    case install
    case deleteModel
    case deleteEveryModel
}

/// Its launch removal holds until released; it records what it was asked to do, in order.
nonisolated private final class HeldLaunchRemovalModelInstaller: TranscriptionModelInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private let removalRelease = DispatchSemaphore(value: 0)
    private var didStartRemoval = false
    private var recordedEvents: [String] = []

    var hasStartedRemoval: Bool {
        lock.withLock { didStartRemoval }
    }

    var events: [String] {
        lock.withLock { recordedEvents }
    }

    func releaseRemoval() {
        removalRelease.signal()
    }

    func installedSummary(modelIdentifier: String, version: String) throws -> OpenCastWhisperModelInstalledSummary {
        throw OpenCastTranscriptionError.modelNotInstalled(modelIdentifier: modelIdentifier, version: version)
    }

    func fetchManifest() async throws -> RemoteWhisperModelManifest {
        RemoteWhisperModelManifest(
            schemaVersion: 1,
            generatedAt: "2026-12-03T00:00:00Z",
            models: [
                RemoteWhisperModel(
                    modelID: "parakeet-tdt-0.6b-v2",
                    version: "20250925_464MB-v1",
                    modelFolder: "model",
                    tokenizerFolder: "tokenizer",
                    totalByteCount: 9,
                    treeSHA256: String(repeating: "b", count: 64),
                    files: []
                ),
            ]
        )
    }

    func install(
        manifest: RemoteWhisperModelManifest,
        modelIdentifier: String,
        version: String,
        progress: OpenCastWhisperModelInstallProgressHandler?
    ) async throws -> OpenCastWhisperModelInstalledSummary {
        record("install")
        return OpenCastWhisperModelInstalledSummary(
            modelIdentifier: modelIdentifier,
            version: version,
            totalByteCount: 9,
            treeSHA256: String(repeating: "b", count: 64)
        )
    }

    func deleteInstalledModel(modelIdentifier: String, version: String) throws {
        record("delete model")
    }

    func deleteInstalledModels(modelIdentifier: String) throws {
        lock.withLock { didStartRemoval = true }
        _ = removalRelease.wait(timeout: .now() + 60)
    }

    func deleteStagingDirectory() throws {
        record("launch removal")
    }

    func deleteAllInstalledModels() throws {
        record("delete every model")
    }

    private func record(_ event: String) {
        lock.withLock { recordedEvents.append(event) }
    }
}

/// Finishes its install, folder and all, only when released, even after it is cancelled.
nonisolated private final class LateFinishingModelInstaller: TranscriptionModelInstalling, @unchecked Sendable {
    let finish = AsyncTestGate()
    private let installStore: OpenCastWhisperModelInstallStore
    private let lock = NSLock()
    private var didStartInstall = false
    private var didSeeCancellation = false
    private var didFinishInstall = false

    init(rootDirectory: URL) {
        installStore = OpenCastWhisperModelInstallStore(rootDirectory: rootDirectory)
    }

    var hasStartedInstall: Bool {
        lock.withLock { didStartInstall }
    }

    var wasCancelled: Bool {
        lock.withLock { didSeeCancellation }
    }

    var hasFinishedInstall: Bool {
        lock.withLock { didFinishInstall }
    }

    func installedSummary(modelIdentifier: String, version: String) throws -> OpenCastWhisperModelInstalledSummary {
        try installStore.installedSummary(modelIdentifier: modelIdentifier, version: version)
    }

    func fetchManifest() async throws -> RemoteWhisperModelManifest {
        RemoteWhisperModelManifest(
            schemaVersion: 1,
            generatedAt: "2026-12-03T00:00:00Z",
            models: [
                RemoteWhisperModel(
                    modelID: "parakeet-tdt-0.6b-v2",
                    version: "20250925_464MB-v1",
                    modelFolder: "model",
                    tokenizerFolder: "tokenizer",
                    totalByteCount: 9,
                    treeSHA256: String(repeating: "b", count: 64),
                    files: []
                ),
            ]
        )
    }

    func install(
        manifest: RemoteWhisperModelManifest,
        modelIdentifier: String,
        version: String,
        progress: OpenCastWhisperModelInstallProgressHandler?
    ) async throws -> OpenCastWhisperModelInstalledSummary {
        lock.withLock { didStartInstall = true }
        await withTaskCancellationHandler {
            await finish.wait()
        } onCancel: {
            self.lock.withLock { self.didSeeCancellation = true }
        }
        try writeInstalledModel(modelIdentifier, version: version, in: installStore.rootDirectory)
        lock.withLock { didFinishInstall = true }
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
