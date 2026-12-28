import SwiftData
import SwiftUI

struct AutomaticDownloadDefaultsSection: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext

    @State private var isConfirmingDetection = false

    var body: some View {
        let needsLimit = appModel.downloadSettings.defaultKeepLimit == .noLimit
        Section {
            Toggle("Download New Episodes", isOn: downloadBinding)
                .accessibilityIdentifier("download-settings-default-download")
                .disabled(needsLimit)
            Toggle("Detect Ads in New Episodes", isOn: detectionBinding)
                .accessibilityIdentifier("download-settings-default-detect-ads")
                .disabled(needsLimit)
                .alert("Detect ads in new episodes?", isPresented: $isConfirmingDetection) {
                    Button("Turn On", action: enableDetection)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This turns on downloads and scans for new releases from shows using these defaults, including future subscriptions. Each scan uses your AI Services key or trial and may cost money. Keep Downloaded can remove unplayed audio and its ad skips.")
                }
        } header: {
            Text("Defaults for New Episodes")
        } footer: {
            if needsLimit {
                Text("Choose a Keep Downloaded limit under Storage to enable these defaults. You can still turn on individual shows below.")
            } else {
                Text("These defaults apply to future releases on this device, including new subscriptions. Shows keep their exceptions, including No Limit. Each scan uses your AI Services key or trial. Turning off scans leaves queued scans in place.")
            }
        }
    }

    private var downloadBinding: Binding<Bool> {
        Binding {
            appModel.downloadSettings.defaultAutoDownloadsNewEpisodes
        } set: { enabled in
            appModel.setDefaultAutoDownloadsNewEpisodes(enabled, modelContext: modelContext)
        }
    }

    private var detectionBinding: Binding<Bool> {
        Binding {
            appModel.downloadSettings.defaultDetectsAdsInNewEpisodes
        } set: { enabled in
            if enabled {
                isConfirmingDetection = true
            } else {
                appModel.setDefaultDetectsAdsInNewEpisodes(false, modelContext: modelContext)
            }
        }
    }

    private func enableDetection() {
        appModel.setDefaultDetectsAdsInNewEpisodes(true, modelContext: modelContext)
    }
}
