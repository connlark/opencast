import OpenCastTranscription
import SwiftData
import SwiftUI

struct SettingsWhisperModelSection: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext

    @State private var selectedChoice = TranscriptionModelChoice.defaultChoice
    @State private var installDialogChoice = TranscriptionModelChoice.defaultChoice
    @State private var isConfirmingInstall = false
    @State private var isConfirmingRepair = false
    @State private var isConfirmingDelete = false
    @State private var loadedModelState = TranscriptionModelState.unknown
    @State private var choiceFailureMessage: String?

    var body: some View {
        Section {
            Picker("Transcript Model", selection: $selectedChoice) {
                ForEach(TranscriptionModelChoice.allCases) { choice in
                    Text(choice.title)
                        .tag(choice)
                }
            }
            .pickerStyle(.segmented)

            Text(selectedChoice.detail)
                .font(.footnote)
                .foregroundStyle(.secondary)

            statusRow

            switch modelState {
            case .unknown, .notInstalled, .failed:
                Button(installButtonTitle(for: selectedChoice), systemImage: "arrow.down.circle", action: confirmInstall)
            case .checking:
                ProgressView("Checking Model")
            case .installing(let progress):
                SettingsTranscriptionModelInstallProgressView(progress: progress)
                Button("Cancel Install", systemImage: "xmark.circle", role: .cancel, action: cancelInstall)
            case .installed:
                Button("Check Model", systemImage: "arrow.clockwise", action: checkModel)
                deleteButton
            case .repairAvailable:
                Button("Repair Model", systemImage: "wrench.and.screwdriver", action: confirmRepair)
                    .confirmationDialog(
                        "Repair speech model?",
                        isPresented: $isConfirmingRepair,
                        titleVisibility: .visible
                    ) {
                        Button("Repair Model", action: repairModel)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("The installed receipt does not match the signed manifest. The model will be reinstalled.")
                    }
                deleteButton
            case .deleting:
                ProgressView("Deleting Model")
            }
        } header: {
            Text("Speech Model")
        }
        .confirmationDialog(
            installConfirmationTitle,
            isPresented: $isConfirmingInstall,
            titleVisibility: .visible
        ) {
            Button(installButtonTitle(for: installDialogChoice), action: installModel)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(installConfirmationMessage)
        }
        .alert(choiceFailureMessage ?? "", item: $choiceFailureMessage) { _ in
        }
        .onChange(of: selectedChoice) { _, newChoice in
            pick(newChoice)
        }
        .onChange(of: isConfirmingInstall) { _, isPresented in
            guard !isPresented else {
                return
            }
            selectedChoice = appModel.transcriptionModels.selectedChoice
        }
        .onChange(of: appModel.transcriptionModels.selectedChoice) { _, storeChoice in
            guard selectedChoice != storeChoice else {
                return
            }
            selectedChoice = storeChoice
        }
        .task {
            selectedChoice = appModel.transcriptionModels.selectedChoice
        }
        .task(id: selectedChoice) {
            guard case .unknown = appModel.transcriptionModels.state(for: selectedChoice.model) else {
                return
            }
            let loadedState = await Self.loadModelState(selectedChoice.model)
            guard !Task.isCancelled else {
                return
            }
            loadedModelState = loadedState
        }
    }

    private var statusRow: some View {
        LabeledContent {
            Text(statusText)
        } label: {
            Label("Status", systemImage: statusSystemImage)
        }
    }

    private var deleteButton: some View {
        Button(deleteButtonTitle, systemImage: "trash", role: .destructive, action: confirmDelete)
            .confirmationDialog(
                deleteConfirmationTitle,
                isPresented: $isConfirmingDelete,
                titleVisibility: .visible
            ) {
                Button(deleteButtonTitle, role: .destructive, action: deleteModel)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Completed transcripts stay on this device. New \(selectedChoice.title) transcripts require reinstalling this model.")
            }
    }

    private var modelState: TranscriptionModelState {
        let storeState = appModel.transcriptionModels.state(for: selectedChoice.model)
        if case .unknown = storeState {
            return loadedModelState
        }
        return storeState
    }

    private var statusText: String {
        switch modelState {
        case .unknown:
            "Unknown"
        case .notInstalled:
            "Not Installed"
        case .checking:
            "Checking"
        case .installing(let progress):
            "Installing, \(byteCount(progress.completedByteCount)) of \(byteCount(progress.totalByteCount))"
        case .installed(let summary):
            "Installed, \(byteCount(summary.totalByteCount))"
        case .repairAvailable:
            "Repair Required"
        case .deleting:
            "Deleting"
        case .failed(let message):
            message
        }
    }

    private var statusSystemImage: String {
        switch modelState {
        case .installed:
            "checkmark.circle.fill"
        case .repairAvailable, .failed:
            "exclamationmark.triangle.fill"
        case .installing, .checking, .deleting:
            "clock"
        case .unknown, .notInstalled:
            "waveform"
        }
    }

    private func pick(_ choice: TranscriptionModelChoice) {
        guard choice != appModel.transcriptionModels.selectedChoice else {
            return
        }
        if choice == .accurateParakeet, needsInstall(choice.model) {
            installDialogChoice = choice
            isConfirmingInstall = true
            return
        }
        storeChoice(choice)
    }

    private func needsInstall(_ model: DownloadableTranscriptionModel) -> Bool {
        switch appModel.transcriptionModels.state(for: model) {
        case .checking, .installing, .deleting:
            false
        case .unknown, .notInstalled, .installed, .repairAvailable, .failed:
            (try? appModel.transcriptionModels.installedSummary(for: model)) == nil
        }
    }

    private func storeChoice(_ choice: TranscriptionModelChoice) {
        guard choice != appModel.transcriptionModels.selectedChoice else {
            return
        }
        do {
            try appModel.transcriptionModels.setSelectedChoice(choice, modelContext: modelContext)
        } catch {
            choiceFailureMessage = "Unable to update transcript model: \(error.localizedDescription)"
            selectedChoice = appModel.transcriptionModels.selectedChoice
        }
    }

    private func confirmInstall() {
        installDialogChoice = selectedChoice
        isConfirmingInstall = true
    }

    private func confirmRepair() {
        isConfirmingRepair = true
    }

    private func confirmDelete() {
        isConfirmingDelete = true
    }

    private func installModel() {
        let choice = installDialogChoice
        guard appModel.installTranscriptionModel(choice.model) else {
            if choice != appModel.transcriptionModels.selectedChoice,
               case .failed(let message) = appModel.transcriptionModels.state(for: choice.model) {
                choiceFailureMessage = message
            }
            return
        }
        storeChoice(choice)
    }

    private func repairModel() {
        appModel.repairTranscriptionModel(selectedChoice.model)
    }

    private func deleteModel() {
        appModel.deleteTranscriptionModel(selectedChoice.model)
    }

    private func cancelInstall() {
        appModel.cancelTranscriptionModelInstall(selectedChoice.model)
    }

    private func checkModel() {
        appModel.checkTranscriptionModel(selectedChoice.model)
    }

    @concurrent
    private static func loadModelState(_ model: DownloadableTranscriptionModel) async -> TranscriptionModelState {
        let installStore = OpenCastWhisperModelInstallStore()
        do {
            let summary = try installStore.installedSummary(
                modelIdentifier: model.modelIdentifier,
                version: model.version
            )
            return .installed(summary)
        } catch let error as OpenCastTranscriptionError {
            guard case .modelNotInstalled = error else {
                return .failed(error.localizedDescription)
            }
            return .notInstalled
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func installButtonTitle(for choice: TranscriptionModelChoice) -> String {
        "Install \(choice.title) Model"
    }

    private var deleteButtonTitle: String {
        "Delete \(selectedChoice.title) Model"
    }

    private var installConfirmationTitle: String {
        "Install \(installDialogChoice.title.lowercased()) speech model?"
    }

    private var deleteConfirmationTitle: String {
        "Delete \(selectedChoice.title.lowercased()) speech model?"
    }

    private var installConfirmationMessage: String {
        switch installDialogChoice {
        case .fastTinyEnglish:
            "The tiny English model is about 50 MB and keeps transcription fastest."
        case .accurateParakeet:
            "The Parakeet model is about 465 MB and improves transcript accuracy for shows in English. Keep opencast open until it finishes."
        }
    }

    private func byteCount(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }
}
