import OpenCastAnalysis
import SwiftUI

struct SettingsAIServicesProviderRow: View {
    @Environment(OpenCastAppModel.self) private var appModel

    let provider: AnalysisProvider

    @State private var isEditingKey = false

    var body: some View {
        let presence = appModel.analysisKeys.presence(for: provider)
        let notice: String? = if appModel.analysisKeys.lastReadFailed(provider) {
            AIServicesCopy.statusUnavailable
        } else if provider == .custom && appModel.analysisKeys.customEndpointNeedsTest {
            "Test on this device"
        } else {
            nil
        }

        Button(action: editKey) {
            LabeledContent {
                Text(notice ?? AIServicesCopy.status(presence))
                    .foregroundStyle(.secondary)
            } label: {
                Text(provider.displayName)
                    .foregroundStyle(Color.primary)
            }
        }
        .accessibilityLabel(provider.displayName)
        .accessibilityValue(notice ?? AIServicesCopy.statusAccessibilityValue(presence))
        .accessibilityHint(AIServicesCopy.providerRowHint(provider))
        .accessibilityIdentifier("AI Services Provider \(provider.rawValue)")
        .sheet(isPresented: $isEditingKey) {
            AnalysisProviderKeySheet(provider: provider)
                .environment(appModel)
        }
    }

    private func editKey() {
        isEditingKey = true
    }
}
