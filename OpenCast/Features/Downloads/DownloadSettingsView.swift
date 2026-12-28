import SwiftData
import SwiftUI

struct DownloadSettingsView: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext

    @State private var isConfirmingDeleteAll = false
    @State private var pendingLimit: DownloadKeepLimit?

    private var errorMessage: String? {
        appModel.downloadSettings.lastErrorMessage ?? appModel.downloads.lastErrorMessage
    }

    var body: some View {
        Form {
            AutomaticDownloadDefaultsSection()

            Section {
                Toggle("Wi-Fi Only for Automatic Downloads", isOn: requiresWiFiBinding)
                    .accessibilityIdentifier("download-settings-wifi-only-toggle")
            } footer: {
                Text("When on, shows set to download new episodes wait for Wi-Fi. Downloads you start yourself use any connection.")
            }

            Section {
                DownloadKeepLimitPicker(
                    selection: defaultKeepLimitBinding,
                    requiresLimit: appModel.downloadSettings.defaultAutoDownloadsNewEpisodes
                )
                .accessibilityIdentifier("download-settings-keep-limit-picker")
                .alert("Change Keep Downloaded?", item: $pendingLimit) { limit in
                    Button("Apply Limit", role: .destructive) {
                        appModel.setDefaultKeepLimit(limit, modelContext: modelContext)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { limit in
                    Text("Setting \(limit.title) per show can immediately delete older downloads, including episodes you saved yourself. Shows with their own limits keep them. \(DownloadSettingsCopy.scannedEpisodesSentence)")
                }

                Toggle("Delete Downloads After Played", isOn: autoDeletesPlayedDownloadsBinding)
                    .accessibilityIdentifier("download-settings-auto-delete-toggle")

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("Storage")
            } footer: {
                Text(
                    "Keep Downloaded applies to every show without its own limit. When a show has more downloads than its limit, the oldest downloads are removed. \(DownloadSettingsCopy.keptDownloadsSentence) \(DownloadSettingsCopy.scannedEpisodesSentence)"
                )
            }

            Section("Shows") {
                if appModel.library.subscriptions.isEmpty {
                    Text("Subscribe to a show to set its download options.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appModel.library.subscriptions) { subscription in
                        NavigationLink(value: AppRoute.podcastDownloadSettings(feedURL: subscription.feedURL)) {
                            DownloadSettingsShowRow(subscription: subscription)
                        }
                        .accessibilityIdentifier("download-settings-show-\(subscription.feedURL)")
                    }
                }
            }

            Section {
                if appModel.downloads.completedDownloadCount > 0 {
                    Button(
                        "Delete All Downloads",
                        systemImage: "trash",
                        role: .destructive,
                        action: confirmDeleteAll
                    )
                    .confirmationDialog(
                        "Delete all downloaded episodes?",
                        isPresented: $isConfirmingDeleteAll,
                        titleVisibility: .visible
                    ) {
                        Button("Delete Downloads", role: .destructive, action: deleteAllDownloads)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Downloaded files will be removed from this device. Subscriptions and listening progress are unchanged. \(DownloadSettingsCopy.scannedEpisodesSentence)")
                    }
                }
            } footer: {
                HelpFooterLink(title: "How downloads and storage work", topicID: HelpTopicID.storage)
            }
        }
        .settingsSubscreen(title: "Download Settings")
    }

    private var requiresWiFiBinding: Binding<Bool> {
        Binding {
            appModel.downloadSettings.autoDownloadsRequireWiFi
        } set: { requiresWiFi in
            appModel.setAutoDownloadsRequireWiFi(requiresWiFi, modelContext: modelContext)
        }
    }

    private var defaultKeepLimitBinding: Binding<DownloadKeepLimit?> {
        Binding {
            appModel.downloadSettings.defaultKeepLimit
        } set: { keepLimit in
            guard let keepLimit, keepLimit != appModel.downloadSettings.defaultKeepLimit else {
                return
            }
            let currentLimit = appModel.downloadSettings.defaultKeepLimit.maximumCount ?? .max
            if let count = keepLimit.maximumCount, count < currentLimit, appModel.downloads.completedDownloadCount > count {
                pendingLimit = keepLimit
            } else {
                appModel.setDefaultKeepLimit(keepLimit, modelContext: modelContext)
            }
        }
    }

    private var autoDeletesPlayedDownloadsBinding: Binding<Bool> {
        Binding {
            appModel.downloads.autoDeletesPlayedDownloads
        } set: { isEnabled in
            appModel.downloads.setAutoDeletesPlayedDownloads(isEnabled, modelContext: modelContext)
        }
    }

    private func confirmDeleteAll() {
        isConfirmingDeleteAll = true
    }

    private func deleteAllDownloads() {
        appModel.deleteAllDownloads(modelContext: modelContext)
    }
}
