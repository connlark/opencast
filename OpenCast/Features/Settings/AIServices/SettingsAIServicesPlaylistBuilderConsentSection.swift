import OpenCastAnalysis
import SwiftData
import SwiftUI

struct SettingsAIServicesPlaylistBuilderConsentSection: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext
    @State private var withdrawnHere: Set<AnalysisProvider> = []
    @State private var withdrawFailed = false

    var body: some View {
        if appModel.isPlaylistBuilderEligible {
            let consent = appModel.playlistBuilderConsent
            let providers = AnalysisProvider.allCases.filter {
                $0 != .custom && (consent.isGranted($0) || withdrawnHere.contains($0))
            }
            if !providers.isEmpty {
                Section {
                    Text(AIServicesCopy.playlistBuilderConsentLine)
                    ForEach(providers, id: \.self) { provider in
                        Toggle(AIServicesCopy.shortName(provider), isOn: isAllowed(provider))
                            .disabled(!consent.isGranted(provider))
                    }
                } header: {
                    Text(AIServicesCopy.playlistBuilderConsentHeader)
                } footer: {
                    if withdrawFailed {
                        Text(AIServicesCopy.playlistBuilderConsentWithdrawFailed)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
    }

    /// Only withdraws: a grant here would skip the disclosure the builder shows first.
    private func isAllowed(_ provider: AnalysisProvider) -> Binding<Bool> {
        Binding {
            appModel.playlistBuilderConsent.isGranted(provider)
        } set: { isAllowed in
            if !isAllowed {
                withdraw(provider)
            }
        }
    }

    private func withdraw(_ provider: AnalysisProvider) {
        withdrawnHere.insert(provider)
        if !appModel.playlistBuilderConsent.withdraw(provider, modelContext: modelContext) {
            withdrawFailed = true
        }
    }
}
