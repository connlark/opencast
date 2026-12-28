import SwiftData
import SwiftUI

struct PodcastDownloadSettingsView: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext

    @State private var isConfirmingDeleteDownloads = false

    let feedURL: String

    private var title: String {
        appModel.library.subscriptions.first { $0.feedURL == feedURL }?.title
            ?? appModel.library.podcastCache(for: feedURL)?.title
            ?? "Download Settings"
    }

    private var errorMessage: String? {
        appModel.downloadSettings.lastErrorMessage ?? appModel.downloads.lastErrorMessage
    }

    private var detectionDefault: LocalizedStringKey {
        let settings = appModel.downloadSettings
        guard settings.defaultDetectsAdsInNewEpisodes else { return "Default (Off)" }
        return settings.autoDownloadsNewEpisodes(forPodcastID: feedURL) ? "Default (On)" : "Default (Paused)"
    }

    private var detectionIsPaused: Bool {
        let settings = appModel.downloadSettings
        return settings.detectAdsOverride(forPodcastID: feedURL) == true
            && !settings.autoDownloadsNewEpisodes(forPodcastID: feedURL)
    }

    var body: some View {
        let completedRecords = appModel.downloads.records.filter {
            $0.podcastID == feedURL && $0.state == .completed
        }
        Form {
            Section {
                NewEpisodeOverridePicker(
                    title: "Download New Episodes",
                    defaultLabel: appModel.downloadSettings.defaultAutoDownloadsNewEpisodes ? "Default (On)" : "Default (Off)",
                    selection: autoDownloadBinding
                )
                .accessibilityIdentifier("podcast-download-settings-auto-download-picker")
                NewEpisodeOverridePicker(
                    title: "Detect Ads in New Episodes",
                    defaultLabel: detectionDefault,
                    selection: detectAdsBinding
                )
                .accessibilityIdentifier("podcast-download-settings-detect-ads-picker")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if detectionIsPaused {
                        Text("Ad detection is paused. It will resume when downloads turn back on.")
                    }
                    Text(
                        appModel.downloadSettings.autoDownloadsRequireWiFi
                            ? "Default follows Download Settings. Switching from off to on includes the newest episode if available and waits for Wi-Fi."
                            : "Default follows Download Settings. Switching from off to on includes the newest episode if available and uses any connection."
                    )
                    Text(DownloadSettingsCopy.detectAdsInNewEpisodesFooter)
                }
            }

            Section {
                DownloadKeepLimitPicker(
                    selection: keepLimitBinding,
                    followedDefault: appModel.downloadSettings.defaultKeepLimit
                )
                .accessibilityIdentifier("podcast-download-settings-keep-limit-picker")

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            } footer: {
                Text(
                    "When this show has more downloads than its limit, the oldest downloads are removed. \(DownloadSettingsCopy.keptDownloadsSentence) \(DownloadSettingsCopy.scannedEpisodesSentence)"
                )
            }

            if !completedRecords.isEmpty {
                Section {
                    LabeledContent(
                        "Downloaded",
                        value: DownloadsStorageText.summary(
                            episodeCount: completedRecords.count,
                            byteCount: completedRecords.reduce(0) { $0 + max($1.bytesReceived, 0) }
                        )
                    )

                    Button(
                        "Delete This Show’s Downloads",
                        systemImage: "trash",
                        role: .destructive,
                        action: confirmDeleteDownloads
                    )
                    .confirmationDialog(
                        "Delete all downloads for this podcast?",
                        isPresented: $isConfirmingDeleteDownloads,
                        titleVisibility: .visible
                    ) {
                        Button("Delete All Downloads", role: .destructive, action: deleteDownloads)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Downloaded audio for this podcast will be removed from this device. \(DownloadSettingsCopy.scannedEpisodesSentence)")
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var autoDownloadBinding: Binding<Bool?> {
        Binding {
            appModel.downloadSettings.autoDownloadOverride(forPodcastID: feedURL)
        } set: { isEnabled in
            appModel.setAutoDownloadsNewEpisodes(isEnabled, forPodcastID: feedURL, modelContext: modelContext)
        }
    }

    private var detectAdsBinding: Binding<Bool?> {
        Binding {
            appModel.downloadSettings.detectAdsOverride(forPodcastID: feedURL)
        } set: { isEnabled in
            appModel.setDetectsAdsInNewEpisodes(isEnabled, forPodcastID: feedURL, modelContext: modelContext)
        }
    }

    private var keepLimitBinding: Binding<DownloadKeepLimit?> {
        Binding {
            appModel.downloadSettings.keepLimitOverride(forPodcastID: feedURL)
        } set: { keepLimit in
            appModel.setKeepLimitOverride(keepLimit, forPodcastID: feedURL, modelContext: modelContext)
        }
    }

    private func confirmDeleteDownloads() {
        isConfirmingDeleteDownloads = true
    }

    private func deleteDownloads() {
        appModel.deleteDownloads(forPodcastID: feedURL, modelContext: modelContext)
    }
}
