import Foundation
import Observation
import OpenCastTranscription
import SwiftData

@Observable
final class TranscriptionModelStore {
    static let modelChoicePreferenceKey = "transcription.model.choice"

    @ObservationIgnored private let stateChanges = StoreChangeNotifier()

    private(set) var selectedChoice: TranscriptionModelChoice = .defaultChoice {
        didSet {
            if selectedChoice != oldValue {
                onAccurateChange?()
            }
        }
    }
    // One property a model, so a view that reads one model's state is not redrawn by another's
    // install progress.
    private var whisperTinyState: TranscriptionModelState = .unknown {
        didSet {
            notifyIfChanged(from: oldValue, to: whisperTinyState)
        }
    }
    private var parakeetState: TranscriptionModelState = .unknown {
        didSet {
            notifyIfChanged(from: oldValue, to: parakeetState)
            if parakeetState != oldValue {
                onAccurateChange?()
            }
        }
    }
    private var knownInstalledModels: Set<DownloadableTranscriptionModel> = []
    @ObservationIgnored var onAccurateChange: (() -> Void)?
    @ObservationIgnored var onAccurateInstallBegan: (() -> Void)?

    @ObservationIgnored private let installer: any TranscriptionModelInstalling
    @ObservationIgnored private let removesRetiredInstalls: Bool
    @ObservationIgnored private var operationTasks: [DownloadableTranscriptionModel: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeInstallOperationIDs: [DownloadableTranscriptionModel: UUID] = [:]
    /// Started once by `load` or the first operation, whichever comes first, and awaited by every operation:
    ///   install: writes into the staging folder
    ///   removal: deletes the staging folder
    @ObservationIgnored private var retiredInstallsRemoval: Task<Void, Never>?

    init(
        installer: any TranscriptionModelInstalling = RemoteTranscriptionModelInstaller(),
        removesRetiredInstalls: Bool = true
    ) {
        self.installer = installer
        self.removesRetiredInstalls = removesRetiredInstalls
    }

    func state(for model: DownloadableTranscriptionModel) -> TranscriptionModelState {
        switch model {
        case .whisperTiny:
            whisperTinyState
        case .parakeet:
            parakeetState
        }
    }

    /// For render paths, with no disk read: a manifest check, running or failed, leaves a model installed.
    func isKnownInstalled(_ model: DownloadableTranscriptionModel) -> Bool {
        knownInstalledModels.contains(model)
    }

    func installedSummary(for model: DownloadableTranscriptionModel) throws -> OpenCastWhisperModelInstalledSummary {
        try installer.installedSummary(modelIdentifier: model.modelIdentifier, version: model.version)
    }

    func isOperationRunning(for model: DownloadableTranscriptionModel) -> Bool {
        operationTasks[model] != nil
    }

    var changeSequence: Int {
        stateChanges.sequence
    }

    func waitForChange(after sequence: Int) async throws {
        try await stateChanges.wait(after: sequence)
    }

    func loadLocalStatus() {
        for model in DownloadableTranscriptionModel.allCases where operationTasks[model] == nil {
            setState(localStatus(for: model), for: model)
        }
    }

    func load(modelContext: ModelContext) {
        startRetiredInstallsRemoval()
        loadLocalStatus()
        do {
            selectedChoice = try storedChoice(modelContext: modelContext)
        } catch {
            selectedChoice = .defaultChoice
            setState(
                .failed("Unable to load transcript model choice: \(error.localizedDescription)"),
                for: selectedChoice.model
            )
        }
    }

    func setSelectedChoice(
        _ choice: TranscriptionModelChoice,
        modelContext: ModelContext
    ) throws {
        let previousChoice = selectedChoice
        selectedChoice = choice
        do {
            try LocalPreferenceRecord.upsert(
                key: Self.modelChoicePreferenceKey,
                value: choice.rawValue,
                modelContext: modelContext
            )
            try modelContext.save()
        } catch {
            selectedChoice = previousChoice
            throw error
        }
    }

    @discardableResult
    func install(_ model: DownloadableTranscriptionModel) -> Bool {
        startInstall(model)
    }

    @discardableResult
    func repair(_ model: DownloadableTranscriptionModel) -> Bool {
        startInstall(model)
    }

    func cancelInstall(_ model: DownloadableTranscriptionModel) {
        operationTasks[model]?.cancel()
    }

    func checkRemoteManifest(_ model: DownloadableTranscriptionModel) {
        guard operationTasks[model] == nil else {
            return
        }

        operationTasks[model] = Task { [self] in
            setState(.checking, for: model)
            do {
                let manifest = try await installer.fetchManifest()
                try Task.checkCancellation()
                let manifestState = try checkedState(manifest: manifest, model: model)
                setState(manifestState, for: model)
            } catch is CancellationError {
                setState(localStatus(for: model), for: model)
            } catch {
                setState(.failed(error.localizedDescription), for: model)
            }
            operationTasks[model] = nil
        }
    }

    func remoteByteCount(for model: DownloadableTranscriptionModel) async throws -> Int64 {
        let manifest = try await installer.fetchManifest()
        return try remoteModel(in: manifest, model: model).totalByteCount
    }

    func deleteInstalledModel(_ model: DownloadableTranscriptionModel) {
        guard operationTasks[model] == nil else {
            return
        }

        let retiredInstallsRemoval = startRetiredInstallsRemoval()
        operationTasks[model] = Task {
            await retiredInstallsRemoval?.value
            setState(.deleting, for: model)
            do {
                try installer.deleteInstalledModel(modelIdentifier: model.modelIdentifier, version: model.version)
                setState(localStatus(for: model), for: model)
            } catch {
                setState(.failed(error.localizedDescription), for: model)
            }
            operationTasks[model] = nil
        }
    }

    func deleteAllInstalledModels() async throws {
        await startRetiredInstallsRemoval()?.value
        // An install still finishing would put its folder back after the delete.
        while let operationTask = operationTasks.values.first {
            operationTask.cancel()
            await operationTask.value
        }

        for model in DownloadableTranscriptionModel.allCases {
            setState(.deleting, for: model)
        }
        do {
            try installer.deleteAllInstalledModels()
            loadLocalStatus()
        } catch {
            for model in DownloadableTranscriptionModel.allCases {
                setState(.failed(error.localizedDescription), for: model)
            }
            throw error
        }
    }

    func resetAfterDataNuke() {
        for operationTask in operationTasks.values {
            operationTask.cancel()
        }
        operationTasks.removeAll()
        activeInstallOperationIDs.removeAll()
        selectedChoice = .defaultChoice
        loadLocalStatus()
    }

    func fail(_ message: String, for model: DownloadableTranscriptionModel) {
        setState(.failed(message), for: model)
    }

    private func setState(_ state: TranscriptionModelState, for model: DownloadableTranscriptionModel) {
        switch model {
        case .whisperTiny:
            whisperTinyState = state
        case .parakeet:
            parakeetState = state
        }
        switch state {
        case .installed, .repairAvailable:
            if !knownInstalledModels.contains(model) {
                knownInstalledModels.insert(model)
            }
        case .notInstalled:
            if knownInstalledModels.contains(model) {
                knownInstalledModels.remove(model)
            }
        case .unknown, .checking, .installing, .deleting, .failed:
            break
        }
    }

    private func notifyIfChanged(from oldState: TranscriptionModelState, to newState: TranscriptionModelState) {
        guard oldState != newState else {
            return
        }
        stateChanges.notify()
    }

    private func startInstall(_ model: DownloadableTranscriptionModel) -> Bool {
        guard operationTasks[model] == nil else {
            return false
        }

        let operationID = UUID()
        activeInstallOperationIDs[model] = operationID
        let retiredInstallsRemoval = startRetiredInstallsRemoval()
        // Keep the store alive for this finite operation, then clear the task
        // below. The installer's escaping progress callback must stay weak.
        operationTasks[model] = Task { [self] in
            await retiredInstallsRemoval?.value
            if model == .parakeet {
                onAccurateInstallBegan?()
            }
            setState(.checking, for: model)
            do {
                try Task.checkCancellation()
                let manifest = try await installer.fetchManifest()
                let remoteModel = try remoteModel(in: manifest, model: model)
                setState(.installing(OpenCastWhisperModelInstallProgress(
                    modelIdentifier: remoteModel.modelID,
                    version: remoteModel.version,
                    completedFileCount: 0,
                    totalFileCount: remoteModel.files.count,
                    completedByteCount: 0,
                    totalByteCount: remoteModel.totalByteCount,
                    currentFilePath: nil
                )), for: model)
                let summary = try await installer.install(
                    manifest: manifest,
                    modelIdentifier: model.modelIdentifier,
                    version: model.version,
                    progress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.applyInstallProgress(progress, model: model, operationID: operationID)
                        }
                    }
                )
                try Task.checkCancellation()
                activeInstallOperationIDs[model] = nil
                setState(.installed(summary), for: model)
            } catch is CancellationError {
                activeInstallOperationIDs[model] = nil
                setState(localStatus(for: model), for: model)
            } catch {
                activeInstallOperationIDs[model] = nil
                setState(.failed(error.localizedDescription), for: model)
            }
            operationTasks[model] = nil
        }
        return true
    }

    private func applyInstallProgress(
        _ progress: OpenCastWhisperModelInstallProgress,
        model: DownloadableTranscriptionModel,
        operationID: UUID
    ) {
        guard activeInstallOperationIDs[model] == operationID,
              case .installing(let currentProgress) = state(for: model),
              currentProgress.modelIdentifier == progress.modelIdentifier,
              currentProgress.version == progress.version
        else {
            return
        }

        setState(.installing(progress), for: model)
    }

    private func checkedState(
        manifest: RemoteWhisperModelManifest,
        model: DownloadableTranscriptionModel
    ) throws -> TranscriptionModelState {
        let remoteModel = try remoteModel(in: manifest, model: model)
        do {
            let summary = try installedSummary(for: model)
            if summary.treeSHA256.lowercased() == remoteModel.treeSHA256.lowercased() {
                return .installed(summary)
            }
            return .repairAvailable(summary)
        } catch let error as OpenCastTranscriptionError {
            guard case .modelNotInstalled = error else {
                throw error
            }
            return .notInstalled
        }
    }

    private func localStatus(for model: DownloadableTranscriptionModel) -> TranscriptionModelState {
        do {
            return .installed(try installedSummary(for: model))
        } catch let error as OpenCastTranscriptionError {
            guard case .modelNotInstalled = error else {
                return .failed(error.localizedDescription)
            }
            return .notInstalled
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    @discardableResult
    private func startRetiredInstallsRemoval() -> Task<Void, Never>? {
        if removesRetiredInstalls, retiredInstallsRemoval == nil {
            retiredInstallsRemoval = Task(priority: .utility) { [installer] in
                await Self.removeRetiredInstalls(installer)
            }
        }
        return retiredInstallsRemoval
    }

    /// Not remembered: a removal that fails or is cut short is tried again at the next launch.
    @concurrent
    private static func removeRetiredInstalls(_ installer: any TranscriptionModelInstalling) async {
        try? installer.deleteInstalledModels(modelIdentifier: OpenCastWhisperModel.largeV3.rawValue)
        try? installer.deleteStagingDirectory()
    }

    private func storedChoice(modelContext: ModelContext) throws -> TranscriptionModelChoice {
        guard let rawValue = try LocalPreferenceRecord.preference(
            forKey: Self.modelChoicePreferenceKey,
            modelContext: modelContext
        )?.value else {
            return .defaultChoice
        }

        return TranscriptionModelChoice(rawValue: rawValue) ?? .defaultChoice
    }

    private func remoteModel(
        in manifest: RemoteWhisperModelManifest,
        model: DownloadableTranscriptionModel
    ) throws -> RemoteWhisperModel {
        guard let remoteModel = manifest.model(
            modelIdentifier: model.modelIdentifier,
            version: model.version
        ) else {
            throw OpenCastTranscriptionError.remoteManifestMissingModel(
                modelIdentifier: model.modelIdentifier,
                version: model.version
            )
        }
        return remoteModel
    }
}
