import SwiftUI

@main
struct OpenCastApp: App {
    @UIApplicationDelegateAdaptor(OpenCastAppDelegate.self) private var appDelegate

    private let runtime = OpenCastAppRuntime.shared

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if PlaylistBuilderEvaluationRunner.isRequested {
                PlaylistBuilderEvaluationRootView()
            } else {
                rootView
            }
            #else
            rootView
            #endif
        }
        .commands {
            OpenCastCommands()
        }
    }

    private var rootView: some View {
        OpenCastRootView()
            .environment(runtime.appModel)
            .environment(
                \.isAppStoreScreenshotCapture,
                runtime.launchConfiguration.seedsAppStoreScreenshotData
            )
            .environment(
                \.pinsAppStoreAutoSkipPill,
                runtime.launchConfiguration.pinsAppStoreAutoSkipPill
            )
            .environment(
                \.appStoreSoundLabRevealProgress,
                runtime.launchConfiguration.appStoreSoundLabRevealProgress
            )
            .modelContainer(runtime.modelContainer)
            .preferredColorScheme(preferredColorScheme)
    }

    private var preferredColorScheme: ColorScheme? {
        switch runtime.launchConfiguration.forcedAppearance {
        case .system:
            userPreferredColorScheme
        case .dark:
            .dark
        case .light:
            .light
        }
    }

    private var userPreferredColorScheme: ColorScheme? {
        switch runtime.appModel.appearanceSettings.mode {
        case .system:
            nil
        case .dark:
            .dark
        case .light:
            .light
        }
    }
}
