import SwiftData
import SwiftUI

struct OpenCastRootLifecycleModifier: ViewModifier {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    @Binding var hasFlushedProgressForLifecycleExit: Bool
    @State private var hasPendingForegroundMaintenance = false
    @State private var deferredForegroundMaintenanceTask: Task<Void, Never>?
    @State private var deferredTranscriptionInterruptionTask: Task<Void, Never>?
    @State private var foregroundMaintenanceTask: Task<Void, Never>?
    @State private var foregroundSyncedDataRefreshTask: Task<Void, Never>?
    @State private var connectivityRecoveryTask: Task<Void, Never>?
    @State private var hasPendingConnectivityRefresh = false
    @State private var deferredConnectivityRefreshTask: Task<Void, Never>?
    @State private var autoDownloadSceneID = UUID()

    private static let postNowPlayingDismissMaintenanceDelay: TimeInterval = 0.75
    private static let foregroundSyncedDataRefreshInterval: Duration = .seconds(60)

    let performInitialSetup: () async -> Void
    let shouldRunForegroundMaintenance: () -> Bool
    let refreshImportedData: () async -> Void
    let refreshSyncedUserData: () async -> Void
    let runVoiceBoostDeviceProbeIfActive: () async -> Void

    func body(content: Content) -> some View {
        content
            .task {
                appModel.setAutoDownloadsScene(autoDownloadSceneID, isActive: scenePhase == .active)
                appModel.setParakeetPreparerInFront(scenePhase == .active)
                appModel.configureBackgroundSessionExpirations(modelContext: modelContext)
                appModel.startUnattendedQueueWorkObservation(modelContext: modelContext)
                await performInitialSetup()
            }
            .onDisappear {
                appModel.removeAutoDownloadsScene(autoDownloadSceneID)
            }
            .onChange(of: scenePhase) { _, newPhase in
                handleScenePhaseChange(newPhase)
            }
            .onChange(of: appModel.isNowPlayingPresented) { _, isPresented in
                handleNowPlayingPresentationChange(isPresented: isPresented)
            }
            .onChange(of: appModel.playback.state) { _, newState in
                if case .failed(let message) = newState {
                    appModel.lastPlaybackError = message
                }
            }
            .onChange(of: appModel.library.contentRefreshToken) { _, _ in
                if scenePhase == .active {
                    appModel.scheduleAutoDownloadPass(modelContext: modelContext)
                    appModel.runUpNextAutoAddPass(modelContext: modelContext)
                }
            }
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        appModel.isSceneActive = newPhase == .active
        appModel.setParakeetPreparerInFront(newPhase == .active)
        let transcriptionInterruptionDecision = AdFreePassLifecycleInterruptionPolicy(
            scenePhase: newPhase,
            isProtectingBackgroundExecution: appModel.isProtectingLocalBackgroundWork
        ).decision

        switch newPhase {
        case .inactive:
            cancelForegroundMaintenanceTasks()
            if transcriptionInterruptionDecision == .scheduleDelayedInterrupt {
                scheduleTranscriptionInterruptionIfInactivePersists()
            }
            flushProgressForLifecycleExitIfNeeded()
        case .background:
            cancelForegroundMaintenanceTasks()
            deferredTranscriptionInterruptionTask?.cancel()
            deferredTranscriptionInterruptionTask = nil
            if transcriptionInterruptionDecision == .interruptNow {
                interruptActiveTranscriptionForLifecycleExit()
            }
            flushProgressForLifecycleExitIfNeeded()
        case .active:
            deferredTranscriptionInterruptionTask?.cancel()
            deferredTranscriptionInterruptionTask = nil
            hasFlushedProgressForLifecycleExit = false
            appModel.setAutoDownloadsScene(autoDownloadSceneID, isActive: true)
            appModel.resumeEnvironmentalAdFreePassIfNeeded(modelContext: modelContext)
            appModel.reattachRemoteJobsIfNeeded(modelContext: modelContext, trigger: .sceneActivated)
            appModel.sweepNewEpisodeAdDetection(modelContext: modelContext)
            appModel.resumeInterruptedTranscriptAnalyses(modelContext: modelContext)
            appModel.transcriptIntelligence.refreshAvailability()
            appModel.analysisUsage.refreshCurrentMonth()
            startForegroundSyncedDataRefresh()
            // Ahead of the maintenance, which waits while Now Playing is open.
            appModel.refreshCurrentPlaybackSettingsFromStore(modelContext: modelContext)
            runOrDeferForegroundMaintenance()
            startConnectivityRecovery()
        @unknown default:
            break
        }
    }

    private func scheduleTranscriptionInterruptionIfInactivePersists() {
        deferredTranscriptionInterruptionTask?.cancel()
        deferredTranscriptionInterruptionTask = Task {
            try? await Task.sleep(for: AdFreePassLifecycleInterruptionPolicy.inactiveInterruptionDelay)

            guard !Task.isCancelled else {
                return
            }

            interruptActiveTranscriptionForLifecycleExit()
        }
    }

    private func interruptActiveTranscriptionForLifecycleExit() {
        appModel.interruptActiveTranscriptionForLifecycleExit(modelContext: modelContext)
    }

    private func handleNowPlayingPresentationChange(isPresented: Bool) {
        guard !isPresented, scenePhase == .active else {
            return
        }

        if hasPendingForegroundMaintenance {
            scheduleForegroundMaintenanceAfterNowPlayingDismiss()
        } else if hasPendingConnectivityRefresh {
            scheduleConnectivityRefreshAfterNowPlayingDismiss()
        }
    }

    private func runOrDeferForegroundMaintenance() {
        guard !appModel.isNowPlayingPresented else {
            nowPlayingProbeMark("foreground-maintenance-deferred")
            hasPendingForegroundMaintenance = true
            return
        }

        runForegroundMaintenance()
    }

    private func runForegroundMaintenance() {
        deferredForegroundMaintenanceTask?.cancel()
        deferredForegroundMaintenanceTask = nil
        performForegroundMaintenance()
    }

    private func scheduleForegroundMaintenanceAfterNowPlayingDismiss() {
        nowPlayingProbeMark("foreground-maintenance-after-dismiss-scheduled")
        deferredForegroundMaintenanceTask?.cancel()
        deferredForegroundMaintenanceTask = Task {
            try? await Task.sleep(for: .seconds(Self.postNowPlayingDismissMaintenanceDelay))

            guard !Task.isCancelled else {
                return
            }

            guard scenePhase == .active, !appModel.isNowPlayingPresented else {
                hasPendingForegroundMaintenance = true
                return
            }

            performForegroundMaintenance()
            deferredForegroundMaintenanceTask = nil
        }
    }

    private func performForegroundMaintenance() {
        nowPlayingProbeMark("foreground-maintenance-start")
        hasPendingForegroundMaintenance = false
        hasPendingConnectivityRefresh = false
        foregroundMaintenanceTask?.cancel()
        let hadLibrary = appModel.library.hasPublishedLibrary
        appModel.library.refreshProgressRecords(modelContext: modelContext)
        appModel.refreshCurrentPlaybackSettings(modelContext: modelContext)
        appModel.sweepPlayedDownloadsIfEnabled(modelContext: modelContext)
        appModel.trimDownloadsToKeepLimits(modelContext: modelContext)
        foregroundMaintenanceTask = Task {
            // Only the reload + duplicate-repair pass is gated; the cheaper,
            // internally throttled refreshes below always run on activation.
            if shouldRunForegroundMaintenance() {
                await refreshImportedData()
                guard !Task.isCancelled else {
                    return
                }
            }
            await appModel.analysisKeys.refreshPresences()
            guard !Task.isCancelled else {
                return
            }
            if appModel.hasStartedPlaybackSurface || !appModel.library.canRebuildLibrary {
                await appModel.refreshLibraryIfStale(modelContext: modelContext)
            }
            guard !Task.isCancelled else {
                return
            }
            if hadLibrary {
                await appModel.runAutoDownloadPass(modelContext: modelContext)
                guard !Task.isCancelled else {
                    return
                }
                appModel.runUpNextAutoAddPass(modelContext: modelContext)
            }
            appModel.cacheController.pruneIfNeeded()
            guard !Task.isCancelled else {
                return
            }
            await appModel.syncStatus.refreshAccountStatusWithinPatience()
            guard !Task.isCancelled else {
                return
            }
            await appModel.notificationSettings.refreshIfNeeded(
                activePodcastIDs: appModel.library.activePodcastIDs,
                modelContext: modelContext
            )
            guard !Task.isCancelled else {
                return
            }
            await appModel.refreshAnalysisPolicyIfDue()
            guard !Task.isCancelled else {
                return
            }
            await runVoiceBoostDeviceProbeIfActive()
            guard !Task.isCancelled else {
                return
            }
            nowPlayingProbeMark("foreground-maintenance-finished")
            foregroundMaintenanceTask = nil
        }
    }

    private func startForegroundSyncedDataRefresh() {
        foregroundSyncedDataRefreshTask?.cancel()
        foregroundSyncedDataRefreshTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.foregroundSyncedDataRefreshInterval)

                guard !Task.isCancelled else {
                    return
                }

                await refreshSyncedUserData()
            }
        }
    }

    /// A reconnect's refresh waits out Now Playing on its own, not through the
    /// deferred maintenance, which also uploads the notification registration.
    private func startConnectivityRecovery() {
        connectivityRecoveryTask?.cancel()
        connectivityRecoveryTask = nil
        guard appModel.allowsAutomaticFeedRefresh else {
            return
        }

        connectivityRecoveryTask = Task {
            var previousPath: NetworkPathSnapshot?
            for await path in NetworkPathObserver.pathUpdates() {
                let decision = ConnectivityRecoveryPolicy(
                    previousPathWasSatisfied: previousPath?.isSatisfied,
                    pathIsSatisfied: path.isSatisfied,
                    lastRefreshWasOffline: appModel.library.lastRefreshWasOffline
                ).decision
                let reachedAutomaticDownloadNetwork = previousPath.map {
                    !$0.allowsAutomaticDownloads && path.allowsAutomaticDownloads
                } ?? false
                previousPath = path
                await recoverConnectivity(decision)
                if reachedAutomaticDownloadNetwork, !Task.isCancelled, appModel.isSceneActive {
                    appModel.scheduleAutoDownloadPass(modelContext: modelContext)
                }
            }
        }
    }

    private func recoverConnectivity(_ decision: ConnectivityRecoveryDecision) async {
        guard !Task.isCancelled, appModel.isSceneActive else { return }
        switch decision {
        case .doNothing:
            return
        case .clearMarker:
            await appModel.library.recoverConnectivity(refreshesStaleFeeds: false, modelContext: modelContext)
        case .clearMarkerAndRefresh:
            await appModel.library.recoverConnectivity(
                refreshesStaleFeeds: true,
                modelContext: modelContext,
                canRefresh: canRefreshAfterConnectivityRecovery
            )
        }
    }

    private func canRefreshAfterConnectivityRecovery() -> Bool {
        guard !Task.isCancelled, appModel.isSceneActive else { return false }
        if appModel.isNowPlayingPresented {
            hasPendingConnectivityRefresh = true
            return false
        }
        return true
    }

    private func scheduleConnectivityRefreshAfterNowPlayingDismiss() {
        deferredConnectivityRefreshTask?.cancel()
        deferredConnectivityRefreshTask = Task {
            try? await Task.sleep(for: .seconds(Self.postNowPlayingDismissMaintenanceDelay))

            guard !Task.isCancelled,
                  scenePhase == .active,
                  !appModel.isNowPlayingPresented,
                  hasPendingConnectivityRefresh
            else {
                return
            }

            hasPendingConnectivityRefresh = false
            await appModel.library.recoverConnectivity(
                refreshesStaleFeeds: true,
                modelContext: modelContext,
                canRefresh: canRefreshAfterConnectivityRecovery
            )
        }
    }

    private func cancelForegroundMaintenanceTasks() {
        deferredForegroundMaintenanceTask?.cancel()
        deferredForegroundMaintenanceTask = nil
        foregroundMaintenanceTask?.cancel()
        foregroundMaintenanceTask = nil
        foregroundSyncedDataRefreshTask?.cancel()
        foregroundSyncedDataRefreshTask = nil
        connectivityRecoveryTask?.cancel()
        connectivityRecoveryTask = nil
        appModel.library.cancelConnectivityRecovery()
        appModel.setAutoDownloadsScene(autoDownloadSceneID, isActive: false)
        deferredConnectivityRefreshTask?.cancel()
        deferredConnectivityRefreshTask = nil
        hasPendingForegroundMaintenance = false
        hasPendingConnectivityRefresh = false
    }

    private func flushProgressForLifecycleExitIfNeeded() {
        guard !hasFlushedProgressForLifecycleExit else {
            return
        }

        hasFlushedProgressForLifecycleExit = true
        appModel.flushPlaybackProgress(
            modelContext: modelContext,
            refreshObservableProgress: false
        )
    }
}
