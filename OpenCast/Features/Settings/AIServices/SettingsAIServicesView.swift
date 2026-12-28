import OpenCastAnalysis
import SwiftData
import SwiftUI

struct SettingsAIServicesView: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        Form {
            SettingsAIServicesNoticeSection()
            SettingsAIServicesKeysSection()
            SettingsAIServicesProvidersSection()
            SettingsAIServicesPlaylistBuilderConsentSection()
            SettingsAIServicesModelsSection()
            SettingsAIServicesUsageSection()
        }
        .settingsSubscreen(title: AIServicesCopy.screenTitle)
        .task {
            appModel.analysisUsage.refreshCurrentMonth()
            await appModel.analysisKeys.refreshPresences()
        }
        .task(id: appModel.isPlaylistBuilderEligible) {
            readPlaylistBuilderConsent()
        }
    }

    // Read here, not by the consent section: it draws no row until one has been read, and a
    // task on Form content that draws nothing does not run.
    private func readPlaylistBuilderConsent() {
        guard appModel.isPlaylistBuilderEligible else {
            return
        }
        for provider in AnalysisProvider.allCases where provider != .custom {
            _ = appModel.playlistBuilderConsent.isGranted(provider, modelContext: modelContext)
        }
    }
}

#Preview("Dark, Google Key") {
    NavigationStack {
        SettingsAIServicesView()
    }
    .environment(AIServicesPreviewSamples.appModel(savedProviders: [.google: true]))
    .preferredColorScheme(.dark)
}

#Preview("Light, No Keys") {
    NavigationStack {
        SettingsAIServicesView()
    }
    .environment(AIServicesPreviewSamples.appModel())
    .preferredColorScheme(.light)
}
