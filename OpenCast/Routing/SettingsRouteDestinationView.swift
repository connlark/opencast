import SwiftUI

struct SettingsRouteDestinationView: View {
    let route: SettingsRoute

    var body: some View {
        switch route {
        case .hub:
            SettingsView()
                .navigationBarTitleDisplayMode(.large)
        case .playback:
            SettingsPlaybackView()
        case .sleepTimer:
            SettingsSleepTimerView()
        case .autoAddToUpNext:
            SettingsAutoAddToUpNextView()
        case .lookAndFeel:
            SettingsLookAndFeelView()
        case .appIcon:
            SettingsAppIconView()
        case .notices:
            SettingsNoticesView()
        case .notifications:
            SettingsNotificationsView()
        case .transcription:
            SettingsTranscriptionView()
        case .adSkipping:
            SettingsAdSkippingView()
        case .skipSound:
            SettingsSkipSoundView()
        case .aiServices:
            SettingsAIServicesView()
        case .credits:
            SettingsCreditsView()
        case .sync:
            SettingsSyncView()
        case .storage:
            SettingsStorageView()
        case .importExport:
            SettingsImportExportView()
        case .help:
            HelpHubView()
        case .helpTopic(let id):
            HelpTopicView(topicID: id)
        case .about:
            SettingsAboutView()
        case .diagnostics:
            DiagnosticsView()
        case .refreshLogs:
            RefreshLogListView()
        case .deleteData:
            SettingsDeleteDataView()
        }
    }
}
