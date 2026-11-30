import OpenCastAnalysis
import SwiftData
import SwiftUI

struct SettingsAIServicesProvidersSection: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        let features = appModel.analysisModelChoiceFeatures
        Section {
            ForEach(features, id: \.self) { feature in
                modelRow(for: feature)
                    .onAppear(perform: loadChoice(for: feature))
            }
        } header: {
            Text(AIServicesCopy.providerHeader)
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text(footer(listsPlaylistBuilder: features.contains(.playlistBuilder)))
                if let message = appModel.analysisProviderSelection.lastErrorMessage {
                    Text(message)
                        .foregroundStyle(.red)
                }
            }
        }
        // A menu label in a form row resolves the automatic label style to
        // icon-only, and a chip must read as its model. Set here, never
        // inside the chip's menu label (that placement crashed on iOS 27).
        .labelStyle(.titleAndIcon)
    }

    private func modelRow(for feature: AnalysisFeature) -> some View {
        AnalysisProviderPickerRow(title: AIServicesCopy.featureName(feature)) {
            AnalysisProviderPickerChip(
                feature: feature,
                options: options(for: feature),
                selection: appModel.effectiveAnalysisModel(for: feature),
                onSelect: selectModel(for: feature)
            )
        }
    }

    private func footer(listsPlaylistBuilder: Bool) -> String {
        let footer = listsPlaylistBuilder
            ? AIServicesCopy.providersFooterWithPlaylistBuilder
            : AIServicesCopy.providersFooter
        let trial = appModel.analysisPolicy.snapshot.bundle.trial
        return appModel.analysisTrialReachability.isHandoverWindowOpen(trialStartsAt: trial.startsAt, now: .now)
            ? AIServicesCopy.providersFooterInHandoverWindow(footer, date: AIServicesCopy.trialDate(trial.startsAt))
            : footer
    }

    private func loadChoice(for feature: AnalysisFeature) -> () -> Void {
        {
            appModel.analysisProviderSelection.loadChoice(for: feature, modelContext: modelContext)
        }
    }

    private func options(for feature: AnalysisFeature) -> [AnalysisModelEntry] {
        appModel.analysisProviderSelection.modelOptions(
            for: feature,
            presences: appModel.analysisKeys.presences,
            snapshot: appModel.analysisPolicy.snapshot
        )
    }

    private func selectModel(for feature: AnalysisFeature) -> (AnalysisModelIdentity) -> Void {
        { model in
            appModel.analysisProviderSelection.select(model, for: feature, modelContext: modelContext)
        }
    }
}
