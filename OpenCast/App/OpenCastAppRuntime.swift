import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import OpenCastCore
import OpenCastPlayback
import OSLog
import SwiftData

final class OpenCastAppRuntime {
    static let shared = OpenCastAppRuntime()

    let launchConfiguration: OpenCastLaunchConfiguration
    let modelContainer: ModelContainer
    let appModel: OpenCastAppModel
    let performanceDiagnostics = PerformanceDiagnosticsService()

    private init() {
        SearchColdStartProbe.recordProcessStart()
        do {
            let launchConfiguration = OpenCastLaunchConfiguration.current
            self.launchConfiguration = launchConfiguration
            #if DEBUG || OPENCAST_PERFORMANCE_PROBES
            NowPlayingFramePacingProbe.shared.enableIfRequested()
            #endif
            #if DEBUG || INTERNAL_NOTIFICATIONS_DIAGNOSTICS
            if launchConfiguration.resetsAdAnalysisAppAttestCredential {
                try Self.deleteAdAnalysisAppAttestCredentials()
            }
            #endif
            let stores = Self.resolveModelStores(
                layout: .current(),
                usesInMemoryStore: launchConfiguration.usesInMemoryStore,
                relocate: { ModelStoreRelocation.relocate($0) },
                relocationLog: ModelStoreRelocationLog(),
                defaults: .standard
            )
            modelContainer = try OpenCastModelContainerFactory.make(
                inMemory: launchConfiguration.usesInMemoryStore,
                layout: stores.layout
            )
            // Seeds write through the same cache store the app reads.
            let inMemoryCacheStore = launchConfiguration.usesInMemoryStore
                ? SQLiteLocalLibraryCacheStore.inMemory()
                : nil
            if launchConfiguration.seedsUITestData, let inMemoryCacheStore {
                try OpenCastUITestSeedData.seed(
                    in: modelContainer,
                    cacheStore: inMemoryCacheStore,
                    includesCompletedDownload: launchConfiguration.seedsCompletedDownload,
                    includesFailedDownload: launchConfiguration.seedsFailedDownload,
                    includesEpisodeProgress: launchConfiguration.seedsEpisodeProgress,
                    includesCompletedTranscript: launchConfiguration.seedsCompletedTranscript,
                    includesCompletedAdAnalysis: launchConfiguration.seedsCompletedAdAnalysis,
                    includesAdAnalysisSpanAtStart: launchConfiguration.seedsAdAnalysisSpanAtStart
                )
            }
            #if DEBUG
            if launchConfiguration.seedsAppStoreScreenshotData, let inMemoryCacheStore {
                try AppStoreScreenshotSeedData.seed(
                    in: modelContainer,
                    cacheStore: inMemoryCacheStore
                )
            }
            #endif
            if launchConfiguration.seedsOnboardingCompleted {
                try OpenCastUITestSeedData.seedOnboardingCompleted(in: modelContainer)
            }
            if launchConfiguration.seedsAnalysisKeyNoticeSeen {
                try AnalysisUITestFixtures.seedKeyNoticeSeen(in: modelContainer)
            }
            if launchConfiguration.seedsUpNextTab {
                try OpenCastUITestSeedData.seedUpNextTab(in: modelContainer)
            }
            if launchConfiguration.schedulesNotificationLookFixture {
                UITestNotificationLookFixtureScheduler.schedule()
            }
            if launchConfiguration.schedulesAdFreePassNotificationLookFixture {
                UITestAdFreePassNotificationLookFixtureScheduler.schedule()
            }
            #if DEBUG
            if launchConfiguration.schedulesAppStoreAdFreePassNotification {
                AppStoreScreenshotNotificationFixture.schedule()
            }
            if launchConfiguration.schedulesAppStoreEpisodeNotification {
                AppStoreScreenshotEpisodeNotificationFixture.schedule()
            }
            #endif
            let voiceBoostDiagnostics = launchConfiguration.capturesVoiceBoostDiagnostics
                ? VoiceBoostAudioTapDiagnostics()
                : nil
            let cacheController = Self.cacheController()
            let httpClient = URLSessionOpenCastHTTPClient(
                configuration: OpenCastURLSessionFactory.sharedConfiguration(
                    cacheDirectory: cacheController.httpCacheDirectory
                )
            )
            let playback = AVFoundationPlaybackController(
                voiceBoostTapDiagnostics: voiceBoostDiagnostics,
                nowPlayingArtworkLoader: Self.nowPlayingArtworkLoader(cacheController: cacheController)
            )
            let localLibraryCacheStore = Self.localLibraryCacheStore(inMemoryStore: inMemoryCacheStore)
            let library = Self.libraryStore(
                launchConfiguration: launchConfiguration,
                localCacheStore: localLibraryCacheStore
            )
            let onboardingState = OnboardingStateStore()
            let transcriptionModels = launchConfiguration.usesInMemoryStore
                ? TranscriptionModelStore(
                    installer: OpenCastUITestTranscriptionModelInstaller(
                        installedModels: launchConfiguration.seedsTranscriptionModelInstalled ? [.whisperTiny] : []
                    )
                )
                : TranscriptionModelStore(removesRetiredInstalls: !Self.launchRunsTranscriptionModelHarness)
            let syncStatus = Self.syncStatusStore(launchConfiguration: launchConfiguration)
            let appleSpeechAssets = Self.makeAppleSpeechAssetStore()
            let transcriptions = Self.transcriptionStore(launchConfiguration: launchConfiguration)
            let analysisPolicy = Self.analysisPolicyStore(launchConfiguration: launchConfiguration)
            let trialConnection = Self.analysisTrialConnection(launchConfiguration: launchConfiguration)
            let deregistration: AnalysisServicesDeregistration = launchConfiguration.usesInMemoryStore
                ? .init(slots: [:])
                : .live(trialConnection: trialConnection, trialEndpoint: { analysisPolicy.snapshot.bundle.trial.endpoint })
            appModel = OpenCastAppModel(
                cacheController: cacheController,
                httpClient: httpClient,
                library: library,
                localLibraryCacheStore: localLibraryCacheStore,
                downloads: Self.downloadStore(),
                transcriptionModels: transcriptionModels,
                appleSpeechAssets: appleSpeechAssets,
                transcriptions: transcriptions,
                transcriptIntelligence: Self.transcriptIntelligenceStore(launchConfiguration: launchConfiguration),
                analysisPolicy: analysisPolicy,
                analysisKeys: Self.analysisKeyStore(launchConfiguration: launchConfiguration),
                analysisKeyNotice: AnalysisKeyNoticeStore(trialStatus: launchConfiguration.uiTestAnalysisTrialStatus),
                notices: NoticeCenter(mode: launchConfiguration.noticeMode),
                analysisKeyRequired: Self.analysisKeyRequiredPresenter(launchConfiguration: launchConfiguration),
                analysisKeyTester: Self.analysisKeyTester(launchConfiguration: launchConfiguration),
                analysisRuns: Self.analysisRunRecordStore(launchConfiguration: launchConfiguration),
                analysisTrialConnection: trialConnection,
                analysisServicesDeregistration: deregistration,
                analysisTransportFixture: Self.analysisTransportFixture(launchConfiguration: launchConfiguration),
                analysisContinuedTaskScheduler: launchConfiguration.uiTestChaptersSummarySession
                    .map(UITestAnalysisContinuedTaskScheduler.init(mode:)),
                analysisTrialStatusDefaults: Self.analysisTrialStatusDefaults(launchConfiguration: launchConfiguration),
                playback: playback,
                notificationSettings: Self.notificationSettings(),
                onboardingState: onboardingState,
                voiceBoostDiagnostics: voiceBoostDiagnostics,
                exposesVoiceBoostDiagnosticsStatus: launchConfiguration.exposesVoiceBoostDiagnosticsStatus,
                runsVoiceBoostDeviceProbe: launchConfiguration.runsVoiceBoostDeviceProbe,
                podcastDirectoryService: Self.podcastDirectoryService(launchConfiguration: launchConfiguration),
                podcastDirectoryResolver: Self.podcastDirectoryResolver(launchConfiguration: launchConfiguration),
                syncStatus: syncStatus,
                allowsAutomaticFeedRefresh: !launchConfiguration.usesInMemoryStore,
                adFreePassPresentationOverride: launchConfiguration.adFreePassPresentationOverride,
                adFreePassQueueOverride: launchConfiguration.adFreePassQueueOverride,
                uiTestSeededChapters: launchConfiguration.seedsChapters ? OpenCastUITestSeedData.seededChapters : nil,
                siriMediaDiscovery: Self.siriMediaDiscovery(),
                resumeWidgetPublisher: launchConfiguration.usesInMemoryStore ? nil : .shared,
                legacyLocalPlaylists: stores.legacyLocalPlaylists
            )
            // Runs before the first scene is built: the launch's settings load waits
            // for the root view, and the first tab bar needs the Up Next Tab switch.
            appModel.appearanceSettings.loadShowsUpNextTab(modelContext: modelContainer.mainContext)
            #if DEBUG
            if launchConfiguration.seedsUITestData {
                UITestNowPlayingCompletionFixture.installIfRequested(
                    appModel: appModel,
                    modelContext: modelContainer.mainContext
                )
            }
            #endif
        } catch {
            fatalError("Unable to create OpenCast model container: \(error)")
        }
    }

    /// Runs before the container opens, in order: relocation, its log, then the
    /// legacy playlist read at the relocated URL, so the read never depends on
    /// what opening the container does to the playlist tables it no longer maps.
    static func resolveModelStores(
        layout: ModelStoreLayout,
        usesInMemoryStore: Bool,
        relocate: (ModelStoreLayout) -> (layout: ModelStoreLayout, results: [ModelStoreRelocationResult]),
        relocationLog: ModelStoreRelocationLog,
        defaults: UserDefaults
    ) -> (layout: ModelStoreLayout, legacyLocalPlaylists: LegacyLocalPlaylistSnapshot?) {
        guard !usesInMemoryStore else {
            return (layout, nil)
        }
        let relocation = relocate(layout)
        relocationLog.record(relocation.results)
        return (
            relocation.layout,
            legacyLocalPlaylists(storeURL: relocation.layout.localStoreURL, defaults: defaults)
        )
    }

    /// nil once the copy has completed, or when the read fails: a failure must
    /// never reach the launch's `fatalError`, and the next launch retries. An
    /// empty store yields an empty snapshot so the migration records itself done.
    private static func legacyLocalPlaylists(
        storeURL: URL,
        defaults: UserDefaults
    ) -> LegacyLocalPlaylistSnapshot? {
        guard !defaults.bool(forKey: PlaylistLocalStoreMigration.completedDefaultsKey) else {
            return nil
        }
        do {
            return try LegacyLocalPlaylistReader.read(storeURL: storeURL)
                ?? LegacyLocalPlaylistSnapshot()
        } catch {
            Logger(subsystem: "com.connor.opencast", category: "PlaylistMigration")
                .error("legacy playlist read failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // A check launch writes nothing of the listener's: no cache or download folder, no defaults key,
    // no Siri context. These keep each of its stores off them.
    private static func cacheController() -> OpenCastCacheController {
        #if DEBUG
        if PlaylistBuilderEvaluationRunner.isRequested {
            return OpenCastCacheController(
                rootDirectory: FileManager.default.temporaryDirectory
                    .appending(path: "PlaylistBuilderEvaluationCaches-\(UUID().uuidString)", directoryHint: .isDirectory)
            )
        }
        #endif
        return OpenCastCacheController()
    }

    private static func downloadStore() -> DownloadStore {
        #if DEBUG
        if PlaylistBuilderEvaluationRunner.isRequested {
            return DownloadStore(fileStore: EpisodeDownloadFileStore(
                baseDirectory: FileManager.default.temporaryDirectory
                    .appending(path: "PlaylistBuilderEvaluationDownloads-\(UUID().uuidString)", directoryHint: .isDirectory)
            ))
        }
        #endif
        return DownloadStore()
    }

    private static func nowPlayingArtworkLoader(cacheController: OpenCastCacheController) -> SharedNowPlayingArtworkLoader {
        #if DEBUG
        if PlaylistBuilderEvaluationRunner.isRequested {
            return SharedNowPlayingArtworkLoader(artworkLoader: ArtworkLoader(
                diskCache: ArtworkDiskCache(directory: cacheController.artworkCacheDirectory),
                httpClient: URLSessionOpenCastHTTPClient(
                    configuration: OpenCastURLSessionFactory.sharedConfiguration(cacheDirectory: cacheController.httpCacheDirectory)
                )
            ))
        }
        #endif
        return SharedNowPlayingArtworkLoader()
    }

    private static func notificationSettings() -> NotificationSettingsStore {
        #if DEBUG
        if PlaylistBuilderEvaluationRunner.isRequested,
           let defaults = UserDefaults(suiteName: "opencast.evaluation.notifications.\(UUID().uuidString)") {
            return NotificationSettingsStore(
                registrationService: NotificationRegistrationService(tokenStore: NotificationDeviceTokenStore(defaults: defaults))
            )
        }
        #endif
        return NotificationSettingsStore()
    }

    private static func siriMediaDiscovery() -> SiriMediaDiscovery {
        #if DEBUG
        if PlaylistBuilderEvaluationRunner.isRequested {
            return SiriMediaDiscovery(userContextPublisher: { _ in }, interactionDonator: { _ in }, interactionGroupDeleter: { _ in })
        }
        #endif
        return SiriMediaDiscovery()
    }

    private static func transcriptIntelligenceStore(
        launchConfiguration: OpenCastLaunchConfiguration
    ) -> TranscriptIntelligenceStore {
        #if DEBUG
        if let availability = launchConfiguration.uiTestTranscriptIntelligenceAvailability {
            return TranscriptIntelligenceStore(
                client: UITestTranscriptIntelligenceClient(modelAvailability: availability)
            )
        }
        #endif
        return TranscriptIntelligenceStore()
    }

    private static func analysisPolicyStore(
        launchConfiguration: OpenCastLaunchConfiguration
    ) -> AnalysisPolicySnapshotStore {
        guard launchConfiguration.usesInMemoryStore else {
            return .live()
        }
        return .fixed(launchConfiguration.uiTestAnalysisPolicy ?? .baked)
    }

    private static func analysisKeyStore(
        launchConfiguration: OpenCastLaunchConfiguration
    ) -> AnalysisProviderKeyStore {
        guard launchConfiguration.usesInMemoryStore else {
            return AnalysisProviderKeyStore(storage: KeychainAnalysisProviderKeyStorage())
        }
        let syncs = !launchConfiguration.seedsAnalysisKeysLocalOnly
        var seeded: [AnalysisProvider: (AnalysisProviderKey, syncs: Bool)] = [:]
        for provider in launchConfiguration.seededAnalysisKeyProviders {
            seeded[provider] = (AnalysisUITestFixtures.key(for: provider), syncs: syncs)
        }
        let fault = launchConfiguration.uiTestAnalysisKeyStorageFailures
            .map(AnalysisUITestFixtures.keyStorageFault(failing:))
        return AnalysisProviderKeyStore(storage: InMemoryAnalysisProviderKeyStorage(seeded: seeded, fault: fault))
    }

    private static func analysisKeyRequiredPresenter(
        launchConfiguration: OpenCastLaunchConfiguration
    ) -> AnalysisKeyRequiredPresenter {
        let presenter = AnalysisKeyRequiredPresenter()
        if let feature = launchConfiguration.uiTestAnalysisKeyRequiredFeature {
            presenter.present(
                feature: feature,
                trialStatus: launchConfiguration.uiTestAnalysisTrialStatus ?? .exhausted
            )
        }
        return presenter
    }

    private static func analysisTransportFixture(launchConfiguration: OpenCastLaunchConfiguration) -> AnalysisUITestTransportMode? {
        guard var mode = launchConfiguration.uiTestAnalysisTransport else { return nil }
        mode.conversationClient = launchConfiguration.uiTestAnalysisConversationProvider.map { provider in
            AnalysisUITestConversationClient(AnalysisUITestFixtures.conversationScript(for: provider))
        }
        return mode
    }

    private static func analysisRunRecordStore(launchConfiguration: OpenCastLaunchConfiguration) -> AnalysisRunRecordStore {
        guard launchConfiguration.usesInMemoryStore else { return AnalysisRunRecordStore() }
        return AnalysisRunRecordStore(
            directory: FileManager.default.temporaryDirectory.appending(path: "AnalysisRuns-\(UUID().uuidString)", directoryHint: .isDirectory)
        )
    }

    private static func analysisTrialStatusDefaults(launchConfiguration: OpenCastLaunchConfiguration) -> UserDefaults {
        guard launchConfiguration.usesInMemoryStore,
              let suite = UserDefaults(suiteName: "opencast.uitest.trial-status.\(UUID().uuidString)")
        else {
            return .standard
        }
        return suite
    }

    private static func analysisTrialConnection(launchConfiguration: OpenCastLaunchConfiguration) -> AnalysisTrialConnection {
        guard launchConfiguration.usesInMemoryStore else { return AnalysisTrialConnection() }
        let trial = (launchConfiguration.uiTestAnalysisPolicy ?? .baked).bundle.trial
        let status: AnalysisTrialProxyStatus = switch launchConfiguration.uiTestAnalysisTrialStatus {
        case .unitsLeft(let units)?:
            AnalysisTrialProxyStatus(mode: .trial, unitsRemaining: max(units, 0), startsAt: trial.startsAt, monthPaused: false)
        case .exhausted?:
            AnalysisTrialProxyStatus(mode: .trial, unitsRemaining: 0, startsAt: trial.startsAt, monthPaused: false)
        case .notStarted?, nil:
            AnalysisTrialProxyStatus(mode: .open, unitsRemaining: trial.lifetimeUnits, startsAt: trial.startsAt, monthPaused: false)
        }
        return AnalysisTrialConnection(fixtureStatus: status, isFixture: true)
    }

    private static func analysisKeyTester(
        launchConfiguration: OpenCastLaunchConfiguration
    ) -> any AnalysisKeyTesting {
        guard launchConfiguration.usesInMemoryStore else {
            return AnalysisProviderKeyTester()
        }
        return FixedAnalysisKeyTester(
            results: launchConfiguration.uiTestAnalysisKeyTestResults ?? [.accepted],
            delay: .milliseconds(launchConfiguration.uiTestAnalysisKeyTestDelayMilliseconds ?? 0),
            gate: launchConfiguration.uiTestAnalysisKeyTestGated ? AnalysisKeyTestReleaseGate() : nil,
            tierAnswer: launchConfiguration.uiTestAnalysisTransport?.tierAnswer ?? .inconclusive
        )
    }

    /// These runners install models on the shared root through installers of their own.
    private static var launchRunsTranscriptionModelHarness: Bool {
        #if DEBUG
        if TranscriptionProofRunner.isRequested {
            return true
        }
        #endif
        return TranscriptionBenchmarkRunner.isRequested
    }

    private static func makeAppleSpeechAssetStore() -> AppleSpeechAssetStore {
        #if DEBUG
        if let forcedProvider = DebugForcedAppleSpeechAssetProvider.requestedProvider {
            return AppleSpeechAssetStore(provider: forcedProvider)
        }
        #endif
        return AppleSpeechAssetStore()
    }

    private static func transcriptionStore(
        launchConfiguration: OpenCastLaunchConfiguration
    ) -> EpisodeTranscriptionStore {
        #if DEBUG
        if launchConfiguration.completesTranscriptRequestsForUITesting {
            return EpisodeTranscriptionStore(
                transcriber: OpenCastUITestCompletingEpisodeTranscriber()
            )
        }
        #endif
        return EpisodeTranscriptionStore()
    }

    #if DEBUG || INTERNAL_NOTIFICATIONS_DIAGNOSTICS
    private static func deleteAdAnalysisAppAttestCredentials() throws {
        for keychainService in AdAnalysisAppAttestKeychainServices.all + TrialProxyAppAttestKeychainServices.all {
            try AppAttestKeychain(service: keychainService).deleteAll()
        }
    }
    #endif

    private static func localLibraryCacheStore(
        inMemoryStore: SQLiteLocalLibraryCacheStore?
    ) -> (any LocalLibraryCacheStore)? {
        if let databaseURL = SearchColdStartProbe.dedicatedDatabaseURL {
            return SQLiteLocalLibraryCacheStore(databaseURL: databaseURL)
        }
        return inMemoryStore
    }

    private static func libraryStore(
        launchConfiguration: OpenCastLaunchConfiguration,
        localCacheStore: (any LocalLibraryCacheStore)?
    ) -> LibraryStore? {
        guard let localCacheStore else {
            return nil
        }
        let feedService: any FeedService
        if let failureCode = launchConfiguration.uiTestFeedTransportFailure {
            feedService = OpenCastUITestFeedTransportFailureService(code: failureCode)
        } else if launchConfiguration.usesUITestSeedFeedRefreshService {
            feedService = OpenCastUITestSeedFeedRefreshService(
                salvagesFeed: launchConfiguration.salvagesUITestSeedFeedRefresh
            )
        } else {
            return nil
        }
        return LibraryStore(feedService: feedService, localCache: localCacheStore)
    }

    private static func podcastDirectoryService(
        launchConfiguration: OpenCastLaunchConfiguration
    ) -> (any PodcastDirectoryService)? {
        #if DEBUG
        if launchConfiguration.usesUITestDirectoryFixture {
            return OpenCastUITestDirectoryService()
        }
        #endif
        return nil
    }

    private static func podcastDirectoryResolver(
        launchConfiguration: OpenCastLaunchConfiguration
    ) -> DirectoryFeedCandidateResolver? {
        #if DEBUG
        if launchConfiguration.usesUITestDirectoryFixture {
            return DirectoryFeedCandidateResolver(feedService: OpenCastUITestDirectoryFeedService())
        }
        #endif
        return nil
    }

    private static func syncStatusStore(
        launchConfiguration: OpenCastLaunchConfiguration
    ) -> SyncStatusStore {
        #if DEBUG
        if let status = launchConfiguration.uiTestCloudKitAccountStatus {
            return SyncStatusStore(
                accountStatusProvider: OpenCastUITestCloudKitAccountStatusProvider(
                    status: status,
                    delay: .milliseconds(launchConfiguration.uiTestCloudKitAccountStatusDelayMilliseconds ?? 0)
                ),
                accountStatusPatience: launchConfiguration.uiTestCloudKitAccountStatusPatienceMilliseconds
                    .map { .milliseconds($0) } ?? SyncStatusStore.defaultAccountStatusPatience
            )
        }
        #endif
        return SyncStatusStore()
    }
}
