import Foundation
import Observation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import OpenCastCore
import OpenCastPlayback
import OpenCastTranscription
import SwiftData
import UIKit
import UserNotifications

@Observable
final class OpenCastAppModel {
    @ObservationIgnored lazy var systemActions = OpenCastSystemActionRouter(appModel: self)
    var systemSearchRequest: OpenCastSearchRequest?
    /// Only guards against a crash mid-listen: every deliberate exit flushes at once. A short
    /// interval keeps CloudKit's export machinery churning for the whole session.
    static let playbackProgressPersistenceInterval = Duration.seconds(60)

    let cacheController: OpenCastCacheController
    let httpClient: any OpenCastHTTPClient
    let helpContent: HelpContentStore
    let library: LibraryStore
    let downloads: DownloadStore
    let downloadSettings: DownloadSettingsStore
    let upNextAutoAddSettings: UpNextAutoAddSettingsStore
    let transcriptionModels: TranscriptionModelStore
    let parakeetPreparer: ParakeetModelPreparer
    let transcriptionEngineSettings: TranscriptionEngineSettingsStore
    let adDetectionSettings: AdDetectionSettingsStore
    let appleSpeechAssets: AppleSpeechAssetStore
    let transcriptions: EpisodeTranscriptionStore
    let transcriptionRequests: EpisodeTranscriptionRequestCoordinator
    let remoteTranscription: EpisodeRemoteTranscriptionCoordinator
    @ObservationIgnored private let remoteTranscriptionRunner: RemoteTranscriptionJobRunner
    @ObservationIgnored private let remoteJobReattacher: RemoteJobReattacher
    @ObservationIgnored private let adFreePassEnqueueContext: AdFreePassEnqueueContext
    let remoteTranscriptionPurchases: RemoteTranscriptionPurchaseStore
    let adAnalyses: EpisodeAdAnalysisStore
    let transcriptAnalyses: EpisodeTranscriptAnalysisStore
    let publisherChapters: PublisherChaptersStore
    let episodeNotes = EpisodeNotesChangeTracker()
    let transcriptIntelligence: TranscriptIntelligenceStore
    let analysisPolicy: AnalysisPolicySnapshotStore
    let analysisKeys: AnalysisProviderKeyStore
    let analysisProviderSelection: AnalysisProviderSelectionStore
    let analysisUsage: AnalysisUsageStore
    let analysisKeyTier: AnalysisKeyTierStore
    let analysisKeyNotice: AnalysisKeyNoticeStore
    let notices: NoticeCenter
    let analysisKeyRequired: AnalysisKeyRequiredPresenter
    let analysisKeyTester: any AnalysisKeyTesting
    let analysisRuns: AnalysisRunRecordStore
    let analysisTrialStatus: AnalysisTrialStatusCache
    let analysisTrialReachability: AnalysisTrialReachability
    let analysisRoutes: AnalysisRouteResolver
    let analysisTransports: AnalysisTransportFactory
    let analysisTaskArbiter: AnalysisContinuedTaskArbiterImpl
    let analysisExecutionSession: AnalysisExecutionSession
    let adFreePass: EpisodeAdFreePassCoordinator
    let upNextQueue: UpNextQueueStore
    let playlists: PlaylistStore
    let playlistDisplaySettings: PlaylistDisplaySettingsStore
    let isPlaylistBuilderEnabled: Bool
    @ObservationIgnored private var playlistBuilderConsentStore: PlaylistBuilderConsentStore?
    /// Weak, and made with the first session: the sheet that opens a session owns it.
    @ObservationIgnored private var playlistBuilderSessions: NSHashTable<PlaylistBuilderSession>?
    @ObservationIgnored private var playlistBuilderSummaryWrite: Task<Void, Never>?
    @ObservationIgnored private var playlistBuilderDataGeneration = 0
    let adFreePassBackgroundSession: EpisodeAdFreePassBackgroundSession
    let transcriptGenerationBackgroundSession: EpisodeTranscriptGenerationBackgroundSession
    let remoteTranscriptionBackgroundSession: EpisodeRemoteTranscriptionBackgroundSession
    let transcriptImprovement: EpisodeTranscriptImprovementCoordinator
    let playback: AVFoundationPlaybackController
    let appearanceSettings: AppearanceSettingsStore
    let appIcon: AppIconStore
    let podcastEpisodeListSettings: PodcastEpisodeListSettingsStore
    let libraryDisplaySettings: LibraryDisplaySettingsStore
    let inboxEpisodeListSettings: InboxEpisodeListSettingsStore
    let recentSearches: RecentSearchesStore
    let playbackSettings: PlaybackSettingsStore
    let notificationSettings: NotificationSettingsStore
    let onboardingState: OnboardingStateStore
    let voiceBoostDiagnostics: VoiceBoostAudioTapDiagnostics?
    let exposesVoiceBoostDiagnosticsStatus: Bool
    let runsVoiceBoostDeviceProbe: Bool
    let podcastDirectoryService: any PodcastDirectoryService
    let podcastDirectoryResolver: DirectoryFeedCandidateResolver
    let knownPodcasts = KnownPodcastsStore()
    let syncStatus: SyncStatusStore
    let allowsAutomaticFeedRefresh: Bool
    let adFreePassPresentationOverride: EpisodeAdFreePassPresentation?
    let adFreePassNotificationCenter: any AdFreePassNotificationCenter
    private(set) var finishedPlaybackPresentation: FinishedPlaybackPresentation?
    var isSceneActive = true {
        didSet {
            guard !isSceneActive, finishedPlaybackPresentation != nil else {
                return
            }

            dismissNowPlayingAndDiscardFinishedPlayback()
        }
    }
    var nowPlayingPresentationRequest = 0
    private(set) var addToPlaylistPresentationRequest: AddToPlaylistPresentationRequest?
    var isNowPlayingPresented = false
    var hasNowPlayingPresentationContent: Bool {
        playback.currentEpisode != nil || finishedPlaybackPresentation != nil
    }
    var upNextAccessoryEpisode: EpisodeListItemSnapshot? {
        guard hasRestoredPlaybackSurface, !hasNowPlayingPresentationContent else {
            return nil
        }

        for item in upNextQueue.items {
            if let episode = episodeSnapshot(for: item.episodeID) {
                return episode
            }
        }
        return nil
    }
    var showsUpNextAccessory: Bool {
        upNextAccessoryEpisode != nil
    }
    var onboardingPresentationRequest = 0
    var dataNukeConfirmationPresentationRequest = 0
    private(set) var settingsPresentationRequest: SettingsPresentationRequest?
    var lastPlaybackError: String?
    var lastUpNextError: String?
    var lastPlaylistError: String?
    private(set) var currentPlaylistSourceID: String?
    var currentPlaylistSource: PlaylistPlaybackSource? {
        guard let currentPlaylistSourceID,
              let summary = playlists.playlists.first(where: { $0.playlistID == currentPlaylistSourceID })
        else {
            return nil
        }
        return PlaylistPlaybackSource(playlistID: summary.playlistID, name: summary.name)
    }
    /// Every core store is loaded, so list views never derive cross-store state from partial
    /// startup data.
    private(set) var coreStoresHydrated = false
    var lastUnsubscribeErrorMessage: String?
    var importedSubscriptionsNotification: ImportedSubscriptionsNotification?
    var replacesNowPlayingArtworkWithPlaybackDiagnostics = false {
        didSet {
            guard oldValue != replacesNowPlayingArtworkWithPlaybackDiagnostics else {
                return
            }
            playback.setPlaybackDiagnosticsEnabled(replacesNowPlayingArtworkWithPlaybackDiagnostics)
        }
    }
    var isNukingData: Bool {
        dataNuke.isNukingData
    }
    var lastDataNukeErrorMessage: String? {
        dataNuke.lastErrorMessage
    }
    var dataNukeCompletionID: Int {
        dataNuke.completionID
    }
    var displayOnlySkipZones: [PlaybackSkipZone] {
        skipZones.displayOnlySkipZones
    }
    var currentEpisodeChapters: PlaybackChapterList {
        chapters.current
    }
    #if DEBUG
    var lastVoiceBoostDeviceProbeResult: String?
    var lastVoiceBoostDeviceProbeReportStatus: String?
    var lastVoiceBoostDeviceProbeApplicationState: String?
    #endif
    @ObservationIgnored private var coreStoresLoadTask: Task<Void, Never>?
    @ObservationIgnored private var playbackDependenciesLoadTask: Task<Void, Never>?
    @ObservationIgnored private var playbackSurfaceHydrationTask: Task<Void, Never>?
    @ObservationIgnored private var remoteTranscriptionDeliveryTask: Task<Void, Never>?
    private(set) var hasStartedPlaybackSurface = false
    var hasRestoredPlaybackSurface: Bool {
        hasStartedPlaybackSurface && library.hasPublishedLibrary
    }
    @ObservationIgnored private(set) var playbackSurfaceRestorationCount = 0
    @ObservationIgnored var progressiveMP3Defaults = UserDefaults.standard
    @ObservationIgnored var playbackProgressFlushObserver: (() -> Void)?
    @ObservationIgnored private var progressPersistenceTask: Task<Void, Never>?
    @ObservationIgnored private var progressBoundaryPersistenceTask: Task<Void, Never>?
    @ObservationIgnored private let playbackRestorePreference = PlaybackRestorePreferenceStore()
    @ObservationIgnored private(set) var deferredPlaybackTeardownTask: Task<Void, Never>?
    /// Set by launch restore, cleared implicitly by drift: the flush guard
    /// compares against it so a never-played restore never persists its
    /// smart-resume rewind.
    @ObservationIgnored private var restoredUnplayedPlayback: (episodeID: String, position: TimeInterval)?
    @ObservationIgnored private let skipZones: PlaybackSkipZoneCoordinator
    @ObservationIgnored private let chapters: PlaybackChaptersCoordinator
    @ObservationIgnored let downloadCleanup: DownloadCleanupCoordinator
    @ObservationIgnored let autoDownloads: PodcastAutoDownloadCoordinator
    @ObservationIgnored private(set) lazy var newEpisodeAdDetection = makeNewEpisodeAdDetection(
        enqueueContext: adFreePassEnqueueContext,
        skipZones: skipZones
    )
    @ObservationIgnored let upNextAutoAdd: UpNextAutoAddCoordinator
    private(set) var lastAnalysisServicesDeregistrationErrorMessage: String?
    @ObservationIgnored private let appAttestSuspension: AppAttestSuspension
    @ObservationIgnored private let dataNuke: DataNukeRunner
    @ObservationIgnored private let siriMediaDiscovery: SiriMediaDiscovery
    @ObservationIgnored let resumeWidgetPublisher: ResumeWidgetPublisher?
    @ObservationIgnored private var siriMediaUserContextObservationTask: Task<Void, Never>?
    @ObservationIgnored private var hasRunVoiceBoostDeviceProbe = false
    @ObservationIgnored private var importedSubscriptionsNotificationID = 0
    @ObservationIgnored private let unsubscribeSidecarCleanupOverride: ((String, [String], ModelContext) throws -> Void)?
    @ObservationIgnored private let transcriptAnalysisQueue: TranscriptAnalysisQueue
    @ObservationIgnored private var pendingLegacyLocalPlaylists: LegacyLocalPlaylistSnapshot?
    @ObservationIgnored private let playlistMigrationDefaults: UserDefaults

    init(
        appAttestSuspension: AppAttestSuspension = .shared,
        cacheController: OpenCastCacheController = OpenCastCacheController(),
        httpClient: (any OpenCastHTTPClient)? = nil,
        helpContent: HelpContentStore? = nil,
        library: LibraryStore? = nil,
        localLibraryCacheStore: (any LocalLibraryCacheStore)? = nil,
        downloads: DownloadStore = DownloadStore(),
        downloadSettings: DownloadSettingsStore = DownloadSettingsStore(),
        upNextAutoAddSettings: UpNextAutoAddSettingsStore = UpNextAutoAddSettingsStore(),
        currentNetworkPath: @escaping () async -> NetworkPathSnapshot = NetworkPathObserver.currentPath,
        transcriptionModels: TranscriptionModelStore = TranscriptionModelStore(),
        transcriptionEngineSettings: TranscriptionEngineSettingsStore = TranscriptionEngineSettingsStore(),
        adDetectionSettings: AdDetectionSettingsStore = AdDetectionSettingsStore(),
        appleSpeechAssets: AppleSpeechAssetStore = AppleSpeechAssetStore(),
        transcriptions: EpisodeTranscriptionStore = EpisodeTranscriptionStore(),
        adAnalyses: EpisodeAdAnalysisStore = EpisodeAdAnalysisStore(),
        transcriptAnalyses: EpisodeTranscriptAnalysisStore = EpisodeTranscriptAnalysisStore(),
        remoteTranscriptionPurchases: RemoteTranscriptionPurchaseStore? = nil,
        remoteTranscriptionAPI: (any RemoteTranscriptionAPI)? = nil,
        remoteTranscriptionJobStore: RemoteTranscriptionJobStore = RemoteTranscriptionJobStore(),
        transcriptIntelligence: TranscriptIntelligenceStore = TranscriptIntelligenceStore(),
        analysisPolicy: AnalysisPolicySnapshotStore = AnalysisPolicySnapshotStore.live(),
        analysisKeys: AnalysisProviderKeyStore = AnalysisProviderKeyStore(storage: KeychainAnalysisProviderKeyStorage()),
        analysisProviderSelection: AnalysisProviderSelectionStore = AnalysisProviderSelectionStore(),
        analysisUsage: AnalysisUsageStore = AnalysisUsageStore(),
        analysisKeyTier: AnalysisKeyTierStore = AnalysisKeyTierStore(),
        analysisKeyNotice: AnalysisKeyNoticeStore = AnalysisKeyNoticeStore(),
        notices: NoticeCenter = NoticeCenter(),
        analysisKeyRequired: AnalysisKeyRequiredPresenter = AnalysisKeyRequiredPresenter(),
        analysisKeyTester: any AnalysisKeyTesting = AnalysisProviderKeyTester(),
        adFreePass: EpisodeAdFreePassCoordinator = EpisodeAdFreePassCoordinator(),
        upNextQueue: UpNextQueueStore = UpNextQueueStore(),
        playlistDisplaySettings: PlaylistDisplaySettingsStore = PlaylistDisplaySettingsStore(),
        adFreePassBackgroundSession: EpisodeAdFreePassBackgroundSession = EpisodeAdFreePassBackgroundSession(),
        transcriptGenerationBackgroundSession: EpisodeTranscriptGenerationBackgroundSession = EpisodeTranscriptGenerationBackgroundSession(),
        remoteTranscriptionBackgroundSession: EpisodeRemoteTranscriptionBackgroundSession = EpisodeRemoteTranscriptionBackgroundSession(),
        analysisRuns: AnalysisRunRecordStore = AnalysisRunRecordStore(),
        analysisTrialConnection: AnalysisTrialConnection = AnalysisTrialConnection(),
        analysisTrialReachability: AnalysisTrialReachability? = nil,
        analysisServicesDeregistration: AnalysisServicesDeregistration = .init(slots: [:]),
        analysisTransportFixture: AnalysisUITestTransportMode? = nil,
        analysisContinuedTaskScheduler: (any AnalysisContinuedTaskScheduling)? = nil,
        analysisTrialStatusDefaults: UserDefaults = .standard,
        playback: AVFoundationPlaybackController? = nil,
        appearanceSettings: AppearanceSettingsStore = AppearanceSettingsStore(),
        appIcon: AppIconStore = AppIconStore(),
        podcastEpisodeListSettings: PodcastEpisodeListSettingsStore = PodcastEpisodeListSettingsStore(),
        libraryDisplaySettings: LibraryDisplaySettingsStore = LibraryDisplaySettingsStore(),
        inboxEpisodeListSettings: InboxEpisodeListSettingsStore = InboxEpisodeListSettingsStore(),
        recentSearches: RecentSearchesStore = RecentSearchesStore(),
        playbackSettings: PlaybackSettingsStore = PlaybackSettingsStore(),
        notificationSettings: NotificationSettingsStore = NotificationSettingsStore(),
        onboardingState: OnboardingStateStore = OnboardingStateStore(),
        voiceBoostDiagnostics: VoiceBoostAudioTapDiagnostics? = nil,
        exposesVoiceBoostDiagnosticsStatus: Bool = false,
        runsVoiceBoostDeviceProbe: Bool = false,
        podcastDirectoryService: (any PodcastDirectoryService)? = nil,
        podcastDirectoryResolver: DirectoryFeedCandidateResolver? = nil,
        syncStatus: SyncStatusStore = SyncStatusStore(),
        allowsAutomaticFeedRefresh: Bool = true,
        adFreePassPresentationOverride: EpisodeAdFreePassPresentation? = nil,
        adFreePassQueueOverride: AdFreePassQueueUITestOverride? = nil,
        uiTestSeededChapters: PlaybackChapterList? = nil,
        adFreePassNotificationCenter: (any AdFreePassNotificationCenter)? = nil,
        siriMediaDiscovery: SiriMediaDiscovery = SiriMediaDiscovery(),
        resumeWidgetPublisher: ResumeWidgetPublisher? = nil,
        unsubscribeSidecarCleanupOverride: ((String, [String], ModelContext) throws -> Void)? = nil,
        legacyLocalPlaylists: LegacyLocalPlaylistSnapshot? = nil,
        playlistMigrationDefaults: UserDefaults = .standard,
        isPlaylistBuilderEnabled: Bool = PlaylistBuilderFeatureFlags.isEnabledForProcess
    ) {
        // Before any session configuration is built: configurations capture
        // the user agent at creation time.
        if let marketingVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            OpenCastURLSessionFactory.setMarketingVersion(marketingVersion)
        }
        let resolvedHTTPClient = httpClient ?? URLSessionOpenCastHTTPClient(
            configuration: OpenCastURLSessionFactory.sharedConfiguration(
                cacheDirectory: cacheController.httpCacheDirectory
            )
        )

        self.appAttestSuspension = appAttestSuspension
        self.cacheController = cacheController
        self.httpClient = resolvedHTTPClient
        self.helpContent = helpContent ?? HelpContentStore(
            httpClient: resolvedHTTPClient,
            cacheDirectory: cacheController.rootDirectory.appending(path: "HelpContent", directoryHint: .isDirectory)
        )
        let resolvedLibrary = library ?? LibraryStore(
            feedService: DefaultFeedService(httpClient: resolvedHTTPClient),
            localCache: localLibraryCacheStore ?? SQLiteLocalLibraryCacheStore(
                databaseURL: SQLiteLocalLibraryCacheStore.defaultDatabaseURL()
            )
        )
        self.library = resolvedLibrary
        let publisherChapters = PublisherChaptersStore(
            httpClient: resolvedHTTPClient,
            localCache: resolvedLibrary.localCache
        )
        self.publisherChapters = publisherChapters
        self.downloads = downloads
        self.downloadSettings = downloadSettings
        self.upNextAutoAddSettings = upNextAutoAddSettings
        self.transcriptionModels = transcriptionModels
        self.transcriptionEngineSettings = transcriptionEngineSettings
        self.adDetectionSettings = adDetectionSettings
        self.appleSpeechAssets = appleSpeechAssets
        self.transcriptions = transcriptions
        transcriptions.episodeSearchIndexStore = resolvedLibrary.localCache
        let parakeetPreparer = ParakeetModelPreparer {
            let model = OpenCastParakeetModel.v2
            try await ParakeetTranscriptionService(
                model: model,
                modelLocator: DownloadedWhisperModelLocator(modelIdentifier: model.modelIdentifier, version: model.version),
                computeProfile: .backgroundSafe
            ).prepare()
        }
        self.parakeetPreparer = parakeetPreparer
        transcriptions.parakeetPreparer = parakeetPreparer
        transcriptionModels.onAccurateInstallBegan = { [weak parakeetPreparer] in
            parakeetPreparer?.markUnprepared()
        }
        parakeetPreparer.onPrepared = { [weak transcriptions] in
            transcriptions?.noteParakeetModelPrepared()
        }
        self.transcriptionRequests = EpisodeTranscriptionRequestCoordinator(
            library: resolvedLibrary,
            downloads: downloads,
            transcriptionModels: transcriptionModels,
            transcriptionEngineSettings: transcriptionEngineSettings,
            appleSpeechAssets: appleSpeechAssets,
            transcriptions: transcriptions
        )
        let resolvedRemoteTranscriptionAPI: any RemoteTranscriptionAPI
        #if DEBUG
        resolvedRemoteTranscriptionAPI = remoteTranscriptionAPI ?? RemoteTranscriptionAPIClient()
        #else
        resolvedRemoteTranscriptionAPI = remoteTranscriptionAPI ?? RemoteTranscriptionRoutedAPIClient()
        #endif
        let remotePodcastLanguage: (String) -> String? = { [weak resolvedLibrary] podcastID in
            resolvedLibrary?.podcastCache(for: podcastID)?.languageCode
        }
        self.remoteTranscription = EpisodeRemoteTranscriptionCoordinator(
            api: resolvedRemoteTranscriptionAPI,
            downloads: downloads,
            transcriptions: transcriptions,
            store: remoteTranscriptionJobStore,
            podcastLanguageCode: remotePodcastLanguage
        )
        // Cloud detect passes get their own runner over the same job store: references are
        // purpose-keyed and share one balance.
        self.remoteTranscriptionRunner = RemoteTranscriptionJobRunner(
            api: resolvedRemoteTranscriptionAPI,
            downloads: downloads,
            transcriptions: transcriptions,
            store: remoteTranscription.store,
            podcastLanguageCode: remotePodcastLanguage
        )
        self.remoteTranscriptionPurchases = remoteTranscriptionPurchases ?? RemoteTranscriptionPurchaseStore(
            api: resolvedRemoteTranscriptionAPI,
            storeKit: LiveRemoteTranscriptionStoreKitClient()
        )
        #if DEBUG
        if let purchaseFixture = RemoteTranscriptionPurchaseUIFixture.requested() {
            switch purchaseFixture {
            case .reviewScreenshot:
                self.remoteTranscriptionPurchases.applyReviewScreenshotFixture()
            case .unavailable:
                self.remoteTranscriptionPurchases.applyUnavailableFixture()
            case .delayedAvailability:
                self.remoteTranscriptionPurchases.applyDelayedAvailabilityFixture()
            }
        }
        if RemoteTranscriptionDevFlag.isEnabled,
           let fixture = RemoteTranscriptionUIFixture.fromLaunchArguments() {
            fixture.fixture.apply(
                to: remoteTranscription.store,
                episodeID: fixture.episodeID
            )
        }
        #endif
        self.adAnalyses = adAnalyses
        self.transcriptAnalyses = transcriptAnalyses
        self.transcriptIntelligence = transcriptIntelligence
        self.analysisPolicy = analysisPolicy
        self.analysisKeys = analysisKeys
        self.analysisProviderSelection = analysisProviderSelection
        self.analysisUsage = analysisUsage
        self.analysisKeyTier = analysisKeyTier
        self.analysisKeyNotice = analysisKeyNotice
        self.notices = notices
        self.analysisKeyRequired = analysisKeyRequired
        self.analysisKeyTester = analysisKeyTester
        self.analysisRuns = analysisRuns
        let trialStatus = AnalysisTrialStatusCache(defaults: analysisTrialStatusDefaults) { [snapshotStore = analysisPolicy, analysisTrialConnection] in
            await analysisTrialConnection.fetchStatus(trialEndpoint: snapshotStore.snapshot.bundle.trial.endpoint)
        }
        analysisTrialStatus = trialStatus
        let trialReachability = analysisTrialReachability ?? AnalysisTrialReachability { [snapshotStore = analysisPolicy, analysisTrialConnection] in
            await analysisTrialConnection.isReachable(trialEndpoint: snapshotStore.snapshot.bundle.trial.endpoint)
        }
        self.analysisTrialReachability = trialReachability
        analysisTransports = AnalysisTransportFactory(
            policy: analysisPolicy,
            runs: analysisRuns,
            keys: analysisKeys.storage,
            fixture: analysisTransportFixture
        )
        analysisTaskArbiter = AnalysisContinuedTaskArbiterImpl()
        analysisExecutionSession = AnalysisExecutionSession(
            identifier: AnalysisContinuedTaskArbiterImpl.chaptersSummaryIdentifier,
            title: "Chapters & Summary",
            scheduler: analysisContinuedTaskScheduler ?? BGContinuedProcessingAnalysisScheduler(),
            arbiter: analysisTaskArbiter
        )
        analysisTaskArbiter.chaptersSummarySession = analysisExecutionSession
        analysisRoutes = AnalysisRouteResolver(
            keys: analysisKeys,
            policy: analysisPolicy,
            storedChoice: { [analysisProviderSelection] feature in
                analysisProviderSelection.storedChoice(for: feature)
            },
            trialStatus: trialStatus,
            trial: analysisTrialConnection,
            trialReachability: trialReachability,
            runs: analysisRuns
        )
        transcriptAnalysisQueue = TranscriptAnalysisQueue(
            transcriptAnalyses: transcriptAnalyses,
            transcriptions: transcriptions,
            library: resolvedLibrary,
            publisherChapters: publisherChapters
        )
        // Unowned: the library holds this store among its sidecar migrators,
        // so a strong capture is a cycle; the app model keeps both alive.
        let playlists = PlaylistStore(saveSyncedStore: { [unowned resolvedLibrary] modelContext in
            try resolvedLibrary.saveSyncedStore(modelContext)
        })
        // The notes tracker goes first: the applier re-keys notes before any
        // migrator runs, so it must stage them before a later migrator can throw.
        resolvedLibrary.episodeSidecarMigrators = [
            episodeNotes, downloads, transcriptions, adAnalyses, transcriptAnalyses, playlists,
            downloadSettings, libraryDisplaySettings,
        ]
        notificationSettings.feedHealthRecorder = { [weak resolvedLibrary] records in
            await resolvedLibrary?.recordNotificationFeedHealth(records)
        }
        adFreePassEnqueueContext = AdFreePassEnqueueContext(
            downloads: downloads,
            transcriptionModels: transcriptionModels,
            appleSpeechAssets: appleSpeechAssets,
            transcriptions: transcriptions,
            adAnalyses: adAnalyses,
            remoteRunner: remoteTranscriptionRunner,
            remoteJobStore: remoteTranscription.store,
            remotePurchases: self.remoteTranscriptionPurchases
        )
        self.adFreePass = adFreePass
        remoteJobReattacher = RemoteJobReattacher(
            plainTranscription: remoteTranscription,
            cloudRunner: remoteTranscriptionRunner,
            transcriptions: transcriptions,
            resolveEpisode: { [resolvedLibrary, downloads] episodeID in
                Self.episodeSnapshot(for: episodeID, library: resolvedLibrary, downloads: downloads)
            },
            cloudQueueEpisodeIDs: { [adFreePass] in
                var episodeIDs = Set(adFreePass.queueItems.map(\.episodeID))
                if let activeEpisodeID = adFreePass.activeEpisodeID {
                    episodeIDs.insert(activeEpisodeID)
                }
                return episodeIDs
            }
        )
        self.upNextQueue = upNextQueue
        self.playlists = playlists
        pendingLegacyLocalPlaylists = legacyLocalPlaylists
        self.playlistMigrationDefaults = playlistMigrationDefaults
        self.playlistDisplaySettings = playlistDisplaySettings
        self.isPlaylistBuilderEnabled = isPlaylistBuilderEnabled
        self.adFreePassBackgroundSession = adFreePassBackgroundSession
        self.transcriptGenerationBackgroundSession = transcriptGenerationBackgroundSession
        self.remoteTranscriptionBackgroundSession = remoteTranscriptionBackgroundSession
        self.transcriptImprovement = EpisodeTranscriptImprovementCoordinator(
            appleSpeechAssets: appleSpeechAssets,
            transcriptions: transcriptions
        )
        self.playback = playback ?? AVFoundationPlaybackController(
            nowPlayingArtworkLoader: SharedNowPlayingArtworkLoader()
        )
        #if DEBUG
        let logsPlaybackEvents = !PlaylistBuilderEvaluationRunner.isRequested
        #else
        let logsPlaybackEvents = true
        #endif
        // A check launch writes nothing to the listener's playback log.
        if logsPlaybackEvents {
            self.playback.setEventLogHandler { message in
                Task { await PlaybackEventLog.shared.record(message) }
            }
        }
        skipZones = PlaybackSkipZoneCoordinator(
            playback: self.playback,
            downloads: downloads,
            transcriptions: transcriptions,
            adAnalyses: adAnalyses,
            analysisKeys: analysisKeys
        )
        chapters = PlaybackChaptersCoordinator(
            playback: self.playback,
            library: resolvedLibrary,
            transcriptions: transcriptions,
            transcriptAnalyses: transcriptAnalyses,
            publisherChapters: publisherChapters
        )
        downloadCleanup = DownloadCleanupCoordinator(
            downloads: downloads,
            transcriptions: transcriptions,
            library: resolvedLibrary,
            playback: self.playback,
            adFreePass: adFreePass,
            settings: downloadSettings,
            remoteJobEpisodeIDs: { [remoteTranscriptionJobStore] in
                Set(remoteTranscriptionJobStore.references().map(\.episodeID))
            }
        )
        autoDownloads = PodcastAutoDownloadCoordinator(
            library: resolvedLibrary,
            downloads: downloads,
            settings: downloadSettings,
            currentNetworkPath: currentNetworkPath
        )
        upNextAutoAdd = UpNextAutoAddCoordinator(
            library: resolvedLibrary,
            upNextQueue: upNextQueue,
            settings: upNextAutoAddSettings,
            isCurrentEpisode: { [playback = self.playback] episodeID in
                playback.currentEpisode?.id.rawValue == episodeID
            }
        )
        self.appearanceSettings = appearanceSettings
        self.appIcon = appIcon
        self.podcastEpisodeListSettings = podcastEpisodeListSettings
        self.libraryDisplaySettings = libraryDisplaySettings
        self.inboxEpisodeListSettings = inboxEpisodeListSettings
        self.recentSearches = recentSearches
        self.playbackSettings = playbackSettings
        self.notificationSettings = notificationSettings
        self.onboardingState = onboardingState
        self.voiceBoostDiagnostics = voiceBoostDiagnostics
        self.exposesVoiceBoostDiagnosticsStatus = exposesVoiceBoostDiagnosticsStatus
        self.runsVoiceBoostDeviceProbe = runsVoiceBoostDeviceProbe
        let resolvedPodcastDirectoryService = podcastDirectoryService
            ?? Self.defaultPodcastDirectoryService(httpClient: resolvedHTTPClient)
        self.podcastDirectoryService = resolvedPodcastDirectoryService
        self.podcastDirectoryResolver = podcastDirectoryResolver ?? DirectoryFeedCandidateResolver(
            feedService: DefaultFeedService(httpClient: resolvedHTTPClient)
        )
        self.syncStatus = syncStatus
        self.allowsAutomaticFeedRefresh = allowsAutomaticFeedRefresh
        self.adFreePassPresentationOverride = adFreePassPresentationOverride
        self.adFreePassNotificationCenter = adFreePassNotificationCenter ?? UNUserNotificationCenter.current()
        self.siriMediaDiscovery = siriMediaDiscovery
        self.resumeWidgetPublisher = resumeWidgetPublisher
        dataNuke = DataNukeRunner(
            syncStatus: syncStatus,
            library: resolvedLibrary,
            downloads: downloads,
            transcriptions: transcriptions,
            adAnalyses: adAnalyses,
            transcriptAnalyses: transcriptAnalyses,
            transcriptionModels: transcriptionModels,
            cacheController: cacheController,
            siriMediaDiscovery: siriMediaDiscovery,
            customSkipSoundFiles: playbackSettings.customSkipSoundFiles,
            appAttestSuspension: appAttestSuspension
        )
        self.unsubscribeSidecarCleanupOverride = unsubscribeSidecarCleanupOverride
        resolvedLibrary.onFirstPublication = { [weak self] modelContext in
            self?.restoreLibraryPlaybackIfReady(modelContext: modelContext)
        }
        self.transcriptions.onEpisodeStateChanged = { [weak self] episodeID in
            self?.skipZones.refreshIfCurrentEpisode(episodeID: episodeID)
            self?.chapters.refreshIfCurrentEpisode(episodeID: episodeID)
        }
        self.downloads.onEpisodeStateChanged = { [weak self] episodeID in
            self?.autoDownloads.downloadStateChanged(episodeID: episodeID)
            self?.skipZones.refreshIfCurrentEpisode(episodeID: episodeID)
            self?.chapters.refreshIfCurrentEpisode(episodeID: episodeID)
        }
        self.downloads.onDownloadCompleted = { [weak self] record, modelContext in
            // First: a queue entry made now keeps the download from the trim.
            self?.newEpisodeAdDetection.downloadCompleted(episodeID: record.episodeID, modelContext: modelContext)
            self?.downloadCleanup.deferTrim(forPodcastID: record.podcastID, modelContext: modelContext)
        }
        self.downloads.clearTemporaryDownloadMark = { [weak downloads, downloadSettings] id, modelContext in
            // A manual replacement can start before the next sweep sees that the marked download is gone.
            if downloadSettings.detectAdsPendingPodcastID(forEpisodeID: id) != nil,
               downloads?.record(for: id) == nil,
               !downloadSettings.removeDetectAdsPendingMarkers(forEpisodeIDs: [id], modelContext: modelContext) {
                throw EpisodeDownloadError.interrupted
            }
            // A retry or resume now belongs to the listener, even if the original copy did not.
            guard downloadSettings.pauseShorteningDownloadMarks[id] != nil else { return }
            guard downloadSettings.updatePauseShorteningDownloadMarks([id: nil], modelContext: modelContext) else {
                throw EpisodeDownloadError.interrupted
            }
        }
        self.downloads.onEpisodeMigrated = { [downloadSettings] old, new, podcastID, movedDownload, modelContext in
            try downloadSettings.migratePauseShorteningDownloadMark(
                from: old,
                to: new,
                podcastID: podcastID,
                movedDownload: movedDownload,
                modelContext: modelContext
            )
        }
        analysisKeys.onCustomEndpointChange = { [weak self] in
            self?.cancelAnalysisRuns(onProvider: .custom)
        }
        analysisKeys.onCustomAutoSkipChange = { [weak self] in
            self?.skipZones.customAutoSkipChanged()
        }
        self.transcriptAnalyses.producer = makeChaptersSummaryProducer()
        self.transcriptAnalyses.dispatchedRunLookup = { [analysisRuns] episodeID in
            analysisRuns.latestDispatched(feature: .chaptersSummary, episodeID: episodeID).map { record in
                ChaptersSummaryDispatchedRun(
                    runID: record.id,
                    transcriptFingerprint: record.transcriptFingerprint,
                    startedAt: record.startedAt
                )
            }
        }
        self.transcriptAnalyses.openRunEpisodeIDs = { [analysisRuns] in
            analysisRuns.records(limit: AnalysisRunRecordStore.maximumRecords)
                .filter { $0.feature == .chaptersSummary && ($0.state == .dispatched || $0.state == .expired) }
                .map(\.episodeID)
        }
        self.transcriptAnalyses.onRunInterrupted = { [weak self] modelContext in
            guard let self, self.isSceneActive else {
                return
            }
            self.transcriptAnalysisQueue.resumeInterruptedRuns(modelContext: modelContext)
        }
        self.transcriptAnalyses.onEpisodeStateChanged = { [weak self] episodeID in
            self?.chapters.refreshIfCurrentEpisode(episodeID: episodeID)
        }
        transcriptAnalysisQueue.resolveEpisode = { [weak self] episodeID in
            self?.episodeSnapshot(for: episodeID)
        }
        adAnalyses.resolveEpisode = { [weak self] episodeID in self?.episodeSnapshot(for: episodeID) }
        adFreePass.uiTestQueueOverride = adFreePassQueueOverride
        chapters.uiTestOverride = uiTestSeededChapters
        adFreePass.uiTestEpisodeSnapshotResolver = { [weak self] episodeID in
            self?.episodeSnapshot(for: episodeID)
        }
        dataNuke.prepareRuntime = { [weak self] in
            await self?.prepareRuntimeForDataNuke()
        }
        dataNuke.deregisterServices = { [weak self] in
            guard let self else { return }
            appAttestSuspension.suspend()
            let outcomes = await analysisServicesDeregistration.run()
            let failures = outcomes.sorted { $0.key.rawValue < $1.key.rawValue }.compactMap { slot, outcome -> String? in
                let message: String
                switch outcome {
                case .notRegistered, .deregistered: return nil
                case .configurationUnavailable: message = "Service configuration unavailable."
                case .busy: message = "Registration is still in progress."
                case .failed(let error): message = error.localizedDescription
                }
                return "\(slot.rawValue): \(message)"
            }
            self.lastAnalysisServicesDeregistrationErrorMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
        }
        dataNuke.resetRuntime = { [weak self] modelContext in
            await self?.resetRuntimeStateAfterDataNuke(modelContext: modelContext)
        }
        self.transcriptions.onAppleSpeechRunInterrupted = { [weak self] episodeID, restoredPriorTranscript in
            self?.scheduleTranscriptionInterruptedNotificationIfNeeded(
                episodeID: episodeID,
                restoredPriorTranscript: restoredPriorTranscript
            )
        }
        self.adAnalyses.onEpisodeStateChanged = { [weak self] episodeID in
            self?.skipZones.refreshIfCurrentEpisode(episodeID: episodeID)
        }
        // Built here, after the analysis members it reads.
        if adAnalyses.runEnvironment == nil {
            adAnalyses.runEnvironment = EpisodeAdAnalysisLiveRunEnvironment(
                routes: analysisRoutes,
                transports: analysisTransports,
                runs: analysisRuns,
                usage: analysisUsage,
                keyTier: analysisKeyTier,
                trialStatus: analysisTrialStatus,
                policy: analysisPolicy,
                presentKeyRequired: { [weak self] reason in
                    self?.presentAnalysisKeyRequired(feature: .adDetection, reason: reason)
                },
                holdsContinuedProcessingCard: { [weak self] in
                    self?.adFreePassBackgroundSession.isProtectingBackgroundExecution ?? false
                }
            )
        }
        self.adFreePass.onStageChange = { [weak self] stage, queueContext in
            self?.adFreePassBackgroundSession.noteStage(stage, queueContext: queueContext)
        }
        self.adFreePass.onQueueTerminal = { [weak self] outcome in
            guard let self else {
                return
            }
            // Read before the session notes the terminal, which ends its card.
            let wasCardArmed = self.adFreePassBackgroundSession.isArmed
            self.adFreePassBackgroundSession.noteQueueTerminal(outcome)
            self.scheduleAdFreePassCompletionNotificationIfNeeded(terminal: outcome, wasCardArmed: wasCardArmed)
        }
        self.adFreePass.isBackgroundProtected = { [weak self] in
            self?.adFreePassBackgroundSession.isProtectingBackgroundExecution ?? false
        }
        self.adFreePass.allowsUnattendedWork = { [weak self] in
            self?.unattendedQueueWorkPolicy.allowsUnattendedWork ?? false
        }
        self.transcriptions.isInFrontOrUnderCard = { [weak self] in
            guard let self else {
                return false
            }
            return applicationState() != .background || isProtectingLocalBackgroundWork
        }
        transcriptionModels.onAccurateChange = { [weak self] in
            self?.updateParakeetPreparation()
        }
        self.adFreePass.onKeyRequired = { [weak self] reason in
            self?.presentAnalysisKeyRequired(feature: .adDetection, reason: reason)
        }
        analysisTrialStatus.onStatus = { [weak self] status in
            self?.analysisKeyNotice.trialStatus = status
        }
        analysisTaskArbiter.otherCardArmed = { [weak self] in
            guard let self else { return false }
            return self.adFreePassBackgroundSession.isArmed
                || self.transcriptGenerationBackgroundSession.isArmed
                || self.remoteTranscriptionBackgroundSession.isArmed
        }
        self.adFreePass.requiresNonGPUCompute = { [weak self] in
            self?.adFreePassBackgroundSession.requiresNonGPUCompute ?? false
        }
        self.transcriptionRequests.onPhaseChange = { [weak self] phase in
            guard let self else {
                return
            }
            self.transcriptGenerationBackgroundSession.notePhase(phase)
            if phase == .transcribingAppleSpeech {
                self.requestLocalNotificationAuthorizationIfNeeded()
            }
        }
        remoteTranscriptionBackgroundSession.jobStore = remoteTranscription.store
        remoteTranscription.onPhaseChange = { [weak self] episodeID, phase in
            self?.remoteTranscriptionBackgroundSession.notePhase(phase, episodeID: episodeID)
        }
        remoteTranscription.onRunEnded = { [weak self] episodeID, phase, deliveryOwner in
            self?.scheduleRemoteTranscriptionNotificationIfNeeded(
                episodeID: episodeID,
                phase: phase,
                deliveryOwner: deliveryOwner
            )
        }
        transcriptGenerationBackgroundSession.installFraction = { [weak self] in
            guard case .installing(let progress) = self?.transcriptionModels.state(for: .whisperTiny),
                  progress.totalByteCount > 0
            else {
                return nil
            }
            return Double(progress.completedByteCount) / Double(progress.totalByteCount)
        }
        transcriptGenerationBackgroundSession.transcriptionProgress = { [weak self] in
            guard let self,
                  let episodeID = self.transcriptionRequests.request?.episodeID
            else {
                return nil
            }
            return self.transcriptions.progressByEpisodeID[episodeID]
        }
        let playbackController = self.playback
        upNextQueue.onQueueChanged = { [weak playbackController, weak upNextQueue] in
            playbackController?.setHasQueuedNextEpisode(!(upNextQueue?.items.isEmpty ?? true))
        }
        startSiriMediaUserContextObservation()
    }

    deinit {
        siriMediaUserContextObservationTask?.cancel()
        unattendedQueueWorkObservationTask?.cancel()
    }

    func ensureCoreStoresLoaded(modelContext: ModelContext) async {
        playback.setRemotePlaybackRateChangeHandler { [weak self, weak modelContext] rate in
            guard let self, let modelContext else {
                return
            }
            self.setPlaybackRate(rate, modelContext: modelContext)
        }
        playback.setEpisodeFinishedHandler { [weak self, weak modelContext] episode, policy in
            guard let self, let modelContext else {
                return
            }
            handlePlaybackEpisodeFinished(
                episode,
                policy: policy,
                modelContext: modelContext
            )
        }
        playback.setNextTrackHandler { [weak self, weak modelContext] in
            guard let self, let modelContext else {
                return
            }
            if playbackSettings.remoteNextSkipsForward {
                playback.skip(by: playbackSettings.skipForwardOption.seconds)
            } else {
                advanceToNextQueuedEpisode(modelContext: modelContext)
            }
        }
        if let coreStoresLoadTask {
            await coreStoresLoadTask.value
            return
        }

        coreStoresHydrated = false
        let task = Task {
            // Before the library publishes, so a stored layout doesn't
            // flash the default container first, and a stored Inbox filter
            // applies to the first render.
            libraryDisplaySettings.load(modelContext: modelContext)
            playlistDisplaySettings.load(modelContext: modelContext)
            inboxEpisodeListSettings.load(modelContext: modelContext)
            analysisProviderSelection.load(modelContext: modelContext)
            analysisUsage.load(modelContext: modelContext)
            analysisKeyTier.load(modelContext: modelContext)
            analysisKeyNotice.load(modelContext: modelContext)
            notices.load(modelContext: modelContext)
            analysisTrialReachability.start()
            let didLoadLibrary = await library.load(modelContext: modelContext)
            await downloads.load(modelContext: modelContext)
            downloadSettings.load(modelContext: modelContext)
            downloadCleanup.settlePauseShorteningMarks(modelContext: modelContext)
            upNextAutoAddSettings.load(modelContext: modelContext)
            playbackSettings.load(modelContext: modelContext, playback: playback)
            podcastEpisodeListSettings.load(modelContext: modelContext)
            upNextQueue.load(
                resolveEpisode: { [weak self] episodeID in
                    self?.episodeSnapshot(for: episodeID)
                },
                mayPruneUnresolved: didLoadLibrary,
                modelContext: modelContext
            )
            if let message = upNextQueue.consumeLastErrorMessage() {
                lastUpNextError = message
            }
            migrateLegacyLocalPlaylists(modelContext: modelContext)
            playlists.sortOrder = playlistDisplaySettings.sortOrder
            playlists.load(modelContext: modelContext)
            if let message = playlists.consumeLastErrorMessage() {
                lastPlaylistError = message
            }
            coreStoresHydrated = true
            // After hydration: the Keychain read runs off the main actor and
            // no list view waits on it.
            await analysisKeys.refreshPresences()
        }
        coreStoresLoadTask = task
        await task.value
    }

    @discardableResult
    func reloadPlaylistsAfterSyncedChange(modelContext: ModelContext) -> PlaylistReloadChange {
        let change = playlists.reload(modelContext: modelContext)
        // Not the playlist alert: this runs on every synced refresh, and a
        // store that keeps failing would re-present it each time.
        if let message = playlists.consumeLastErrorMessage() {
            syncStatus.recordLibraryActivityFailure(message)
        }
        // A renamed playlist's donations still carry the old name, which Siri
        // would keep offering.
        siriMediaDiscovery.deleteDonations(
            forPlaylistIDs: change.removedPlaylistIDs.union(change.renamedPlaylistIDs)
        )
        return change
    }

    /// A failed pass reloads playlists too: its save can have landed before the failure, and
    /// memory must not write pre-merge content back.
    @discardableResult
    func repairSyncDuplicates(modelContext: ModelContext) async -> SyncRepairResult? {
        let result = await syncStatus.repairDuplicates(modelContext: modelContext, libraryStore: library)
        if result?.playlistRowsChanged ?? true {
            reloadPlaylistsAfterSyncedChange(modelContext: modelContext)
        }
        return result
    }

    func repairSyncDuplicatesReportingActivity(modelContext: ModelContext) async -> Bool {
        syncStatus.beginLibraryActivity(.repairingDuplicates)
        await repairSyncDuplicates(modelContext: modelContext)

        if let errorMessage = syncStatus.lastRepairErrorMessage {
            syncStatus.recordLibraryActivityFailure(errorMessage)
            return false
        }

        return true
    }

    func finishFailedLibraryActivity() -> Bool {
        guard case .failed(let message) = library.state else { return false }
        if library.initialLoadError != nil {
            if syncStatus.libraryActivity.showsProgress {
                syncStatus.finishLibraryActivity()
            }
        } else {
            syncStatus.recordLibraryActivityFailure(message)
        }
        return true
    }

    func reloadPersistedDataAndRepairDuplicates(modelContext: ModelContext) async -> Bool {
        syncStatus.beginLibraryActivity(.reloading)

        do {
            try await library.reloadPersistedData(modelContext: modelContext)
        } catch {
            if !finishFailedLibraryActivity(), syncStatus.libraryActivity == .reloading {
                syncStatus.finishLibraryActivity()
            }
            return false
        }
        reloadPlaylistsAfterSyncedChange(modelContext: modelContext)

        guard await repairSyncDuplicatesReportingActivity(modelContext: modelContext) else {
            return false
        }
        refreshCurrentPlaybackSettings(modelContext: modelContext)
        return true
    }

    /// Runs at most once per launch, before the first playlist load. A failure
    /// leaves the completion flag unset, so the next launch retries.
    private func migrateLegacyLocalPlaylists(modelContext: ModelContext) {
        guard let snapshot = pendingLegacyLocalPlaylists else {
            return
        }
        pendingLegacyLocalPlaylists = nil
        do {
            try PlaylistLocalStoreMigration.apply(
                snapshot,
                modelContext: modelContext,
                defaults: playlistMigrationDefaults,
                save: library.saveSyncedStore
            )
        } catch {
            lastPlaylistError = "Unable to move playlists into iCloud sync: \(error.localizedDescription)"
        }
    }

    /// Transcripts and ad analyses back the skip zones installed on load. A CarPlay-only launch has
    /// no phone setup pass, so both surfaces share this one-shot.
    func ensurePlaybackDependenciesLoaded(modelContext: ModelContext) async {
        if let playbackDependenciesLoadTask {
            await playbackDependenciesLoadTask.value
            return
        }

        let task = Task {
            loadLocalTranscriptionState(modelContext: modelContext)
        }
        playbackDependenciesLoadTask = task
        await task.value
    }

    func ensurePlaybackSurfaceLoaded(modelContext: ModelContext) async {
        await ensureCoreStoresLoaded(modelContext: modelContext)
        await ensurePlaybackDependenciesLoaded(modelContext: modelContext)
    }

    func ensurePlaybackSurfaceHydrated(modelContext: ModelContext) async {
        if let playbackSurfaceHydrationTask {
            await playbackSurfaceHydrationTask.value
            return
        }

        let task = Task {
            await ensurePlaybackSurfaceLoaded(modelContext: modelContext)
            restorePlaybackSurfaceIfNeeded(modelContext: modelContext)
        }
        playbackSurfaceHydrationTask = task
        await task.value
    }

    /// The stale-feed refresh stays out of playback hydration: Siri, App Intents and system actions
    /// share that short-lived path.
    func ensureCarPlaySurfaceHydratedAndRefreshed(modelContext: ModelContext) async {
        await ensurePlaybackSurfaceHydrated(modelContext: modelContext)
        guard !Task.isCancelled else {
            return
        }

        await refreshLibraryIfStale(modelContext: modelContext)
    }

    func restorePlaybackSurfaceIfNeeded(modelContext: ModelContext) {
        guard !hasStartedPlaybackSurface else {
            return
        }

        hasStartedPlaybackSurface = true
        playbackSurfaceRestorationCount += 1
        startPlaybackProgressPersistence(modelContext: modelContext)
        startResumeWidgetPublication()
        restoreLibraryPlaybackIfReady(modelContext: modelContext)
    }

    private func restoreLibraryPlaybackIfReady(modelContext: ModelContext) {
        guard hasRestoredPlaybackSurface else { return }
        restorePreviousPlaybackIfAvailable(modelContext: modelContext)
        restoreAdFreePassQueue(modelContext: modelContext)
    }

    /// Outlives any one scene: a CarPlay-only launch never builds the phone scene.
    func startPlaybackProgressPersistence(modelContext: ModelContext) {
        guard progressPersistenceTask == nil else {
            return
        }

        progressPersistenceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.playbackProgressPersistenceInterval)
                guard let self, !Task.isCancelled else {
                    return
                }
                guard playback.state == .playing else {
                    continue
                }

                flushPlaybackProgress(
                    modelContext: modelContext,
                    refreshObservableProgress: isSceneActive
                )
            }
        }

        progressBoundaryPersistenceTask = Task { [weak self] in
            for await _ in Observations({ self?.playback.progressBoundaryID ?? 0 }) {
                guard let self, !Task.isCancelled else {
                    return
                }

                flushPlaybackProgress(
                    modelContext: modelContext,
                    refreshObservableProgress: isSceneActive && !isNowPlayingPresented
                )
            }
        }
    }

    /// An explicit start position bypasses smart resume and the skip-intro floor.
    func playEpisode(
        _ episode: EpisodeListItemSnapshot,
        at startPosition: TimeInterval? = nil,
        presentsNowPlaying: Bool = true,
        sourcePlaylistID: String? = nil,
        requeuesCurrentEpisode: Bool = true,
        modelContext: ModelContext
    ) throws {
        try play(
            episode,
            source: preferredPlaybackSource(for: episode.episodeID),
            startPosition: startPosition,
            presentsNowPlaying: presentsNowPlaying,
            sourcePlaylistID: sourcePlaylistID,
            requeuesCurrentEpisode: requeuesCurrentEpisode,
            modelContext: modelContext
        )
    }

    @discardableResult
    func advanceToNextQueuedEpisode(modelContext: ModelContext) -> Bool {
        var hadCandidate = false
        var playbackFailureMessage: String?

        while true {
            if library.isAwaitingFirstPublication, let head = upNextQueue.items.first,
               episodeSnapshot(for: head.episodeID) == nil {
                flushPlaybackProgress(modelContext: modelContext)
                lastPlaybackError = library.initialLoadFailure
                return false
            }
            let item: UpNextQueueItem
            switch upNextQueue.popNext(modelContext: modelContext) {
            case .item(let nextItem):
                item = nextItem
                hadCandidate = true
            case .empty:
                flushPlaybackProgress(modelContext: modelContext)
                if hadCandidate {
                    lastPlaybackError = playbackFailureMessage
                        ?? "None of the episodes in Up Next are available to play."
                }
                return false
            case .failure(let message):
                flushPlaybackProgress(modelContext: modelContext)
                lastUpNextError = upNextQueue.consumeLastErrorMessage() ?? message
                return false
            }

            guard let episode = episodeSnapshot(for: item.episodeID) else {
                continue
            }

            do {
                try playEpisode(
                    episode,
                    presentsNowPlaying: false,
                    sourcePlaylistID: item.sourcePlaylistID,
                    requeuesCurrentEpisode: false,
                    modelContext: modelContext
                )
                return true
            } catch {
                playbackFailureMessage = error.localizedDescription
            }
        }
    }

    func handlePlaybackEpisodeFinished(
        _ episode: Episode,
        policy: PlaybackCompletionPolicy,
        modelContext: ModelContext
    ) {
        guard playback.currentEpisode?.id == episode.id else {
            return
        }

        switch policy {
        case .advanceIfQueued:
            guard !advanceToNextQueuedEpisode(modelContext: modelContext) else {
                return
            }
        case .stop:
            flushPlaybackProgress(modelContext: modelContext)
        }

        unloadFinishedPlayback(retainingPresentationFor: episode, modelContext: modelContext)
    }

    @discardableResult
    func replayFinishedPlayback(modelContext: ModelContext) -> Bool {
        guard let finishedPlaybackPresentation else {
            return false
        }

        do {
            try playEpisode(
                finishedPlaybackPresentation.episode,
                presentsNowPlaying: false,
                modelContext: modelContext
            )
            return true
        } catch {
            lastPlaybackError = error.localizedDescription
            return false
        }
    }

    func dismissNowPlayingAndDiscardFinishedPlayback() {
        finishedPlaybackPresentation = nil
        isNowPlayingPresented = false
    }

    private func unloadFinishedPlayback(
        retainingPresentationFor episode: Episode,
        modelContext: ModelContext
    ) {
        nowPlayingProbeMark("playback-finished")
        let episodeSnapshot = currentPlaybackEpisodeSnapshot ?? EpisodeListItemSnapshot(episode: episode)
        if isSceneActive, isNowPlayingPresented {
            finishedPlaybackPresentation = FinishedPlaybackPresentation(episode: episodeSnapshot)
        } else {
            dismissNowPlayingAndDiscardFinishedPlayback()
        }

        unloadPlaybackDeferringBookkeeping(modelContext: modelContext)
    }

    /// Unloads synchronously so the next frame shows the post-playback state. The restore-key clear
    /// and played sweep wait one main-actor turn, not a background queue: neither may be lost on
    /// process death.
    private func unloadPlaybackDeferringBookkeeping(modelContext: ModelContext) {
        playback.unload()
        guard deferredPlaybackTeardownTask == nil else {
            return
        }

        deferredPlaybackTeardownTask = Task { [weak self] in
            self?.finishDeferredPlaybackTeardown(modelContext: modelContext)
        }
    }

    private func finishDeferredPlaybackTeardown(modelContext: ModelContext) {
        deferredPlaybackTeardownTask = nil
        // Replay or a restore may have started a new episode in the meantime;
        // its restore key must survive.
        if playback.currentEpisode == nil {
            playbackRestorePreference.clear(modelContext: modelContext)
            currentPlaylistSourceID = nil
        }
        sweepPlayedDownloadsIfEnabled(modelContext: modelContext)
    }

    @discardableResult
    func performUpNextQueueMutation(_ mutation: () -> Bool) -> Bool {
        guard !mutation() else {
            return true
        }
        lastUpNextError = upNextQueue.consumeLastErrorMessage()
        return false
    }

    /// Refuses the episode in the player here, not only by a disabled button: a menu drawn before
    /// it became current can still fire.
    @discardableResult
    func enqueueInUpNext(
        _ episode: EpisodeListItemSnapshot,
        at position: UpNextQueuePosition,
        modelContext: ModelContext
    ) -> Bool {
        guard !isCurrentEpisode(episode) else {
            return false
        }
        return performUpNextQueueMutation {
            switch position {
            case .next:
                upNextQueue.enqueueNext(episode, modelContext: modelContext)
            case .last:
                upNextQueue.enqueueLast(episode, modelContext: modelContext)
            }
        }
    }

    /// A successful mutation clears the store's message, so consuming after every call is safe.
    @discardableResult
    func performPlaylistMutation<Value>(_ mutation: () -> Value) -> Value {
        let value = mutation()
        if let message = playlists.consumeLastErrorMessage() {
            lastPlaylistError = message
        }
        return value
    }

    @discardableResult
    func deletePlaylist(_ playlistID: String, modelContext: ModelContext) -> Bool {
        let didDelete = performPlaylistMutation { playlists.delete(playlistID, modelContext: modelContext) }
        if didDelete {
            siriMediaDiscovery.deleteDonations(forPlaylistID: playlistID)
        }
        return didDelete
    }

    @discardableResult
    func renamePlaylist(_ playlistID: String, to name: String, modelContext: ModelContext) -> Bool {
        let didRename = performPlaylistMutation { playlists.rename(playlistID, to: name, modelContext: modelContext) }
        if didRename {
            siriMediaDiscovery.deleteDonations(forPlaylistID: playlistID)
        }
        return didRename
    }

    /// Persists the collection order first, so the store only re-sorts to an
    /// order that will survive a relaunch.
    @discardableResult
    func setPlaylistSortOrder(_ sortOrder: PlaylistSortOrder, modelContext: ModelContext) -> Bool {
        guard playlistDisplaySettings.setSortOrder(sortOrder, modelContext: modelContext) else {
            lastPlaylistError = playlistDisplaySettings.lastErrorMessage
            playlistDisplaySettings.clearLastError()
            return false
        }
        playlists.sortOrder = sortOrder
        return true
    }

    /// `replace` starts the first episode before touching the queue, so a failed start leaves the
    /// queue as it was.
    @discardableResult
    func playPlaylist(
        _ playlistID: String,
        mode: PlaylistPlayMode = .replace,
        shuffle: Bool = false,
        presentsNowPlaying: Bool = true,
        modelContext: ModelContext
    ) -> Bool {
        var episodes = playlistPlaybackCandidates(playlistID, smartLimit: Self.smartPlaylistQueueLimit)
        if shuffle, playlists.playlists.first(where: { $0.playlistID == playlistID })?.kind == .manual {
            episodes.shuffle()
        }
        guard let first = episodes.first else {
            lastPlaylistError = Self.nothingToPlayMessage
            return false
        }

        switch mode {
        case .replace:
            do {
                // Up Next is cleared next, so a requeued interrupted episode
                // would be deleted at once and could only leave an error.
                try playEpisode(
                    first,
                    presentsNowPlaying: presentsNowPlaying,
                    sourcePlaylistID: playlistID,
                    requeuesCurrentEpisode: false,
                    modelContext: modelContext
                )
            } catch {
                lastPlaybackError = error.localizedDescription
                return false
            }
            guard upNextQueue.clear(modelContext: modelContext),
                  upNextQueue.enqueueLast(Array(episodes.dropFirst()), source: playlistID, modelContext: modelContext)
            else {
                lastUpNextError = upNextQueue.consumeLastErrorMessage()
                return false
            }
            return true
        case .addAfter:
            // The playing episode never joins the queue behind itself: it would replay from the
            // start once the queue reached it.
            let remainder = episodes.filter { !isCurrentEpisode($0) }
            guard upNextQueue.enqueueLast(remainder, source: playlistID, modelContext: modelContext) else {
                lastUpNextError = upNextQueue.consumeLastErrorMessage()
                return false
            }
            guard playback.currentEpisode == nil else {
                return true
            }
            return advanceToNextQueuedEpisode(modelContext: modelContext)
        }
    }

    @discardableResult
    func playPlaylistItem(
        _ itemID: String,
        in playlistID: String,
        presentsNowPlaying: Bool = true,
        modelContext: ModelContext
    ) -> Bool {
        let resolvedItems = playlists.resolvedItems(in: playlistID) { episodeSnapshot(for: $0) }
        guard let index = resolvedItems.firstIndex(where: { $0.item.itemID == itemID }) else {
            lastPlaylistError = Self.unavailablePlaylistEpisodeMessage
            return false
        }
        return playManualPlaylist(
            from: index,
            of: resolvedItems,
            in: playlistID,
            presentsNowPlaying: presentsNowPlaying,
            modelContext: modelContext
        )
    }

    @discardableResult
    func playPlaylistEpisode(
        _ episodeID: String,
        in playlistID: String,
        presentsNowPlaying: Bool = true,
        modelContext: ModelContext
    ) -> Bool {
        if let summary = playlist(playlistID), summary.kind == .smart {
            let episodes = smartPlaylistEvaluation(for: summary).episodes
            guard let index = episodes.firstIndex(where: { $0.episodeID == episodeID }) else {
                lastPlaylistError = Self.unavailablePlaylistEpisodeMessage
                return false
            }
            let tapped = episodes[index]
            return playPlaylistEpisodes(
                tapped,
                in: playlistID,
                presentsNowPlaying: presentsNowPlaying,
                modelContext: modelContext
            ) {
                var following: [EpisodeListItemSnapshot] = []
                for episode in episodes[(index + 1)...]
                    where episode.episodeID != tapped.episodeID && isSmartPlaylistCandidate(episode) {
                    following.append(episode)
                    if following.count == Self.smartPlaylistQueueLimit - 1 {
                        break
                    }
                }
                return following
            }
        }

        let resolvedItems = playlists.resolvedItems(in: playlistID) { episodeSnapshot(for: $0) }
        guard let index = resolvedItems.firstIndex(where: { $0.item.episodeID == episodeID }) else {
            lastPlaylistError = Self.unavailablePlaylistEpisodeMessage
            return false
        }
        return playManualPlaylist(
            from: index,
            of: resolvedItems,
            in: playlistID,
            presentsNowPlaying: presentsNowPlaying,
            modelContext: modelContext
        )
    }

    private func playManualPlaylist(
        from index: Int,
        of resolvedItems: [PlaylistResolvedItem],
        in playlistID: String,
        presentsNowPlaying: Bool,
        modelContext: ModelContext
    ) -> Bool {
        guard let tapped = resolvedItems[index].snapshot else {
            lastPlaylistError = Self.unavailablePlaylistEpisodeMessage
            return false
        }
        return playPlaylistEpisodes(
            tapped,
            in: playlistID,
            presentsNowPlaying: presentsNowPlaying,
            modelContext: modelContext
        ) {
            resolvedItems[(index + 1)...]
                .compactMap(\.snapshot)
                .filter { $0.episodeID != tapped.episodeID && isPlaylistCandidate($0) }
        }
    }

    /// `following` runs after the start, so played state reflects the previous episode's final
    /// flush.
    private func playPlaylistEpisodes(
        _ tapped: EpisodeListItemSnapshot,
        in playlistID: String,
        presentsNowPlaying: Bool,
        modelContext: ModelContext,
        following: () -> [EpisodeListItemSnapshot]
    ) -> Bool {
        do {
            try playEpisode(
                tapped,
                presentsNowPlaying: presentsNowPlaying,
                sourcePlaylistID: playlistID,
                modelContext: modelContext
            )
        } catch {
            lastPlaybackError = error.localizedDescription
            return false
        }

        guard upNextQueue.enqueueNext(following(), source: playlistID, modelContext: modelContext) else {
            lastUpNextError = upNextQueue.consumeLastErrorMessage()
            return false
        }
        return true
    }

    @discardableResult
    func enqueuePlaylist(
        _ playlistID: String,
        position: UpNextQueuePosition,
        modelContext: ModelContext
    ) -> Bool {
        let candidates = playlistPlaybackCandidates(playlistID, smartLimit: Self.smartPlaylistQueueLimit)
        guard !candidates.isEmpty else {
            lastPlaylistError = Self.nothingToPlayMessage
            return false
        }
        // The playing episode never joins the queue behind itself. When it was the only candidate
        // this is a no-op, not the nothing-to-play error.
        let episodes = candidates.filter { !isCurrentEpisode($0) }
        guard !episodes.isEmpty else {
            return true
        }

        let didEnqueue = switch position {
        case .next:
            upNextQueue.enqueueNext(episodes, source: playlistID, modelContext: modelContext)
        case .last:
            upNextQueue.enqueueLast(episodes, source: playlistID, modelContext: modelContext)
        }
        guard didEnqueue else {
            lastUpNextError = upNextQueue.consumeLastErrorMessage()
            return false
        }
        return true
    }

    func remainingQueuedCount(forPlaylist playlistID: String) -> Int {
        upNextQueue.items.count(where: { $0.sourcePlaylistID == playlistID })
    }

    /// An in-flight download is excluded: restarting it would discard its progress.
    func playlistDownloadAllCandidates(_ playlistID: String) -> [EpisodeListItemSnapshot] {
        playlistPlaybackCandidates(playlistID).filter { downloadMenuState(for: $0) == .available }
    }

    /// Never touches the disk. A smart playlist stops at its first candidate, since a No Limit rule
    /// can list the whole library.
    func hasPlaylistDownloadAllCandidates(_ playlistID: String) -> Bool {
        if let summary = playlist(playlistID), summary.kind == .smart {
            return smartPlaylistEvaluation(for: summary).episodes.contains { episode in
                canStartDownloadAll(episode) && isSmartPlaylistCandidate(episode)
            }
        }
        return playlistPlaybackCandidates(playlistID).contains { canStartDownloadAll($0) }
    }

    private func canStartDownloadAll(_ episode: EpisodeListItemSnapshot) -> Bool {
        switch downloads.record(for: episode.episodeID)?.state {
        case nil, .paused, .failed, .missing:
            true
        case .downloading, .completed:
            false
        }
    }

    /// `DownloadStore` keeps only the latest start failure and a later success clears it, so the
    /// failures are counted here.
    @discardableResult
    func downloadAllPlaylistEpisodes(_ playlistID: String, modelContext: ModelContext) -> Bool {
        let candidates = playlistDownloadAllCandidates(playlistID)
        var failureCount = 0
        var firstFailureMessage: String?
        for episode in candidates where !downloads.startDownload(for: episode, modelContext: modelContext) {
            failureCount += 1
            if firstFailureMessage == nil {
                firstFailureMessage = downloads.lastErrorMessage(for: episode.episodeID)
            }
        }
        guard failureCount > 0 else {
            return true
        }
        lastPlaylistError = Self.downloadAllFailureMessage(
            failureCount: failureCount,
            candidateCount: candidates.count,
            reason: firstFailureMessage
        )
        return false
    }

    private static func downloadAllFailureMessage(failureCount: Int, candidateCount: Int, reason: String?) -> String {
        // Grammar agreement resolves only on the attributed localization path.
        let subject = failureCount == candidateCount
            ? String(AttributedString(localized: "^[\(failureCount) episode](inflect: true)").characters)
            : "\(failureCount) of \(candidateCount) episodes"
        let sentence = "\(subject) could not be downloaded."
        guard let reason else {
            return sentence
        }
        return "\(sentence) \(reason)"
    }

    /// The memo key reads only the tokens the rule depends on, so a view calling this observes
    /// nothing else.
    func smartPlaylistEvaluation(for summary: PlaylistSummary) -> SmartPlaylistEvaluation {
        guard summary.kind == .smart, let rule = summary.rule else {
            return .empty
        }

        let key = SmartPlaylistEvaluationKey(
            ruleJSON: summary.ruleJSON ?? rule.encodedJSON(),
            episodeRevision: library.episodeSearchCorpusRevision,
            progressRevision: rule.readsProgress ? library.progressChangeRevision : nil,
            downloadsRevision: rule.downloadedOnly ? downloads.recordsRevision : nil,
            referenceDate: rule.maximumAgeDays == nil ? nil : library.newEpisodeReferenceDate
        )
        return playlists.smartEvaluations.evaluation(for: summary.playlistID, key: key) {
            SmartPlaylistEvaluator.make(
                rule: rule,
                library: library,
                downloadRecords: downloads.records,
                now: library.newEpisodeReferenceDate
            )
        }
    }

    /// A No Limit rule can list the whole library, and every Up Next edit refetches every queued
    /// row. Matches the largest Limit preset.
    static let smartPlaylistQueueLimit = 100

    private static let nothingToPlayMessage = "Nothing to play. Every episode in this playlist is played or unavailable."
    private static let unavailablePlaylistEpisodeMessage = "This episode is no longer available."

    func playlist(_ playlistID: String) -> PlaylistSummary? {
        playlists.playlists.first { $0.playlistID == playlistID }
    }

    private func playlistPlaybackCandidates(
        _ playlistID: String,
        smartLimit: Int? = nil
    ) -> [EpisodeListItemSnapshot] {
        if let summary = playlist(playlistID), summary.kind == .smart {
            var candidates: [EpisodeListItemSnapshot] = []
            for episode in smartPlaylistEvaluation(for: summary).episodes where isSmartPlaylistCandidate(episode) {
                candidates.append(episode)
                if candidates.count == smartLimit {
                    break
                }
            }
            return candidates
        }
        return playlists.resolvedItems(in: playlistID) { episodeSnapshot(for: $0) }
            .compactMap(\.snapshot)
            .filter { isPlaylistCandidate($0) }
    }

    func hasPlaylistPlaybackCandidates(_ playlistID: String) -> Bool {
        if let summary = playlist(playlistID), summary.kind == .smart {
            return smartPlaylistEvaluation(for: summary).episodes.contains { isSmartPlaylistCandidate($0) }
        }
        return !playlistPlaybackCandidates(playlistID).isEmpty
    }

    func playlistEpisodeCount(for summary: PlaylistSummary) -> Int {
        summary.kind == .smart ? smartPlaylistEvaluation(for: summary).count : summary.itemCount
    }

    private func isPlaylistCandidate(_ episode: EpisodeListItemSnapshot) -> Bool {
        library.progressRecord(for: episode.episodeID)?.isPlayed != true
    }

    /// A position at the end counts as played too, so a Played rule has nothing to play.
    private func isSmartPlaylistCandidate(_ episode: EpisodeListItemSnapshot) -> Bool {
        !library.progressSummary(for: episode).isCompleted
    }

    /// Dynamic enclosure URLs can return a different audio assembly per request, so a completed
    /// download, the copy transcripts and ad analyses describe, wins over streaming.
    private func preferredPlaybackSource(for episodeID: String) -> EpisodePlaybackSource {
        guard let record = downloads.record(for: episodeID),
              record.state == .completed,
              downloads.downloadedFileExists(for: record)
        else {
            return .stream
        }
        return .downloaded(record)
    }

    func episodeSnapshot(for episodeID: String) -> EpisodeListItemSnapshot? {
        Self.episodeSnapshot(for: episodeID, library: library, downloads: downloads)
    }

    private static func episodeSnapshot(
        for episodeID: String,
        library: LibraryStore,
        downloads: DownloadStore
    ) -> EpisodeListItemSnapshot? {
        if let episode = library.episode(with: episodeID) {
            return episode
        }

        guard let downloadRecord = downloads.record(for: episodeID) else {
            return nil
        }

        return EpisodeListItemSnapshot(
            downloadRecord: downloadRecord,
            podcastCache: library.podcastCache(for: downloadRecord.podcastID)
        )
    }

    /// Uses the download only when its trusted hash matches the transcript's source: a different
    /// audio assembly cannot be realigned by any seek.
    func playEpisode(
        _ episode: EpisodeListItemSnapshot,
        at startPosition: TimeInterval?,
        matchingSourceSHA256 sourceSHA256: String,
        presentsNowPlaying: Bool = true,
        autoplay: Bool = true,
        modelContext: ModelContext
    ) throws {
        let source: EpisodePlaybackSource
        if TranscriptSourceAlignment.downloadMatchesTranscript(
            trustedDownloadSHA256: downloads.completedSourceIdentity(for: episode.episodeID)?.sha256,
            documentSHA256: sourceSHA256
        ), let downloadRecord = downloads.record(for: episode.episodeID) {
            source = .downloaded(downloadRecord)
        } else {
            source = preferredPlaybackSource(for: episode.episodeID)
        }
        try play(
            episode,
            source: source,
            startPosition: startPosition,
            presentsNowPlaying: presentsNowPlaying,
            autoplay: autoplay,
            modelContext: modelContext
        )
    }

    func playDownloadedEpisode(
        _ episode: EpisodeListItemSnapshot,
        downloadRecord: EpisodeDownloadRecord,
        modelContext: ModelContext
    ) throws {
        try play(episode, source: .downloaded(downloadRecord), modelContext: modelContext)
    }

    @discardableResult
    func unsubscribe(
        feedURL: String,
        modelContext: ModelContext,
        clearListeningHistory: Bool = false
    ) async -> PodcastUnsubscribeOutcome {
        lastUnsubscribeErrorMessage = nil
        let podcastID = PodcastID(rawValue: feedURL)
        if playback.currentEpisode?.podcastID == podcastID {
            // The position since the last periodic flush must land before unload discards it,
            // unless the history is being cleared.
            if !clearListeningHistory {
                _ = flushPlaybackProgress(modelContext: modelContext)
            }
            dismissNowPlayingAndDiscardFinishedPlayback()
            playback.unload()
            playbackRestorePreference.clear(modelContext: modelContext)
            currentPlaylistSourceID = nil
        }

        // Captured before the authoritative delete clears the feed's cache;
        // the voice-boost sweep needs the episode IDs afterwards.
        let episodeIDs = library.episodes(forPodcastID: feedURL).map(\.episodeID)

        // The authoritative subscription delete runs first: a failure there
        // must leave a still-subscribed feed with its sidecars intact.
        await library.unsubscribe(
            feedURL: feedURL,
            modelContext: modelContext,
            clearListeningHistory: clearListeningHistory
        )
        guard !library.isActivelySubscribed(to: feedURL) else {
            let message = library.lastErrorMessage
                ?? "Unable to remove this podcast."
            lastUnsubscribeErrorMessage = message
            return .failed(message: message)
        }

        // Sidecar cleanup is best-effort once the subscription is gone.
        var sidecarErrorMessage: String?
        if !upNextQueue.removeAll(forPodcastID: feedURL, modelContext: modelContext) {
            sidecarErrorMessage = upNextQueue.lastErrorMessage
        }
        // Downloads go only after the delete is confirmed: files cannot be rolled back, and a
        // re-download may not be byte-identical.
        do {
            try downloadCleanup.deleteDownloads(forPodcastID: feedURL, modelContext: modelContext)
        } catch {
            sidecarErrorMessage = sidecarErrorMessage ?? error.localizedDescription
        }
        if let unsubscribeSidecarCleanupOverride {
            do {
                try unsubscribeSidecarCleanupOverride(feedURL, episodeIDs, modelContext)
            } catch {
                sidecarErrorMessage = sidecarErrorMessage ?? error.localizedDescription
            }
        } else {
            do {
                try adAnalyses.deleteAnalyses(forPodcastID: feedURL, modelContext: modelContext)
                try transcriptAnalyses.deleteAnalyses(forPodcastID: feedURL, modelContext: modelContext)
                try transcriptions.deleteTranscripts(forPodcastID: feedURL, modelContext: modelContext)
            } catch {
                sidecarErrorMessage = sidecarErrorMessage ?? error.localizedDescription
            }
            if !podcastEpisodeListSettings.removePreferences(
                forPodcastID: feedURL,
                modelContext: modelContext
            ) {
                sidecarErrorMessage = sidecarErrorMessage ?? podcastEpisodeListSettings.lastErrorMessage
            }
            if !downloadSettings.removePreferences(
                forPodcastID: feedURL,
                modelContext: modelContext
            ) {
                sidecarErrorMessage = sidecarErrorMessage ?? downloadSettings.lastErrorMessage
            }
            if !upNextAutoAddSettings.removeWatermark(
                forPodcastID: feedURL,
                modelContext: modelContext
            ) {
                sidecarErrorMessage = sidecarErrorMessage ?? upNextAutoAddSettings.lastErrorMessage
            }
            if !playbackSettings.removeVoiceBoostPreferences(
                forEpisodeIDs: episodeIDs,
                modelContext: modelContext
            ) {
                sidecarErrorMessage = sidecarErrorMessage ?? playbackSettings.lastErrorMessage
            }
        }
        let warning = sidecarErrorMessage.map {
            "The podcast was removed, but some of its stored data could not be cleaned up: \($0)"
        }
        lastUnsubscribeErrorMessage = warning
        siriMediaDiscovery.deleteDonations(forPodcastID: feedURL)
        return .removed(warning: warning)
    }

    func loadLocalTranscriptionState(modelContext: ModelContext) {
        transcriptionModels.load(modelContext: modelContext)
        transcriptionEngineSettings.load(modelContext: modelContext)
        adDetectionSettings.load(modelContext: modelContext)
        transcriptions.load(modelContext: modelContext)
        adAnalyses.load(modelContext: modelContext)
        transcriptAnalyses.load(modelContext: modelContext)
        transcriptIntelligence.load(modelContext: modelContext)
        // A device run the last process left dispatched resumes here; the
        // scene-activation call can fire before this load and find nothing.
        transcriptAnalysisQueue.resumeInterruptedRuns(modelContext: modelContext)
        refreshPlaybackSkipZonesForCurrentEpisode()
        Task { [appleSpeechAssets] in
            await appleSpeechAssets.refresh()
        }
    }

    func setParakeetPreparerInFront(_ isInFront: Bool) {
        parakeetPreparer.isInFront = isInFront
        updateParakeetPreparation()
    }

    private func updateParakeetPreparation() {
        parakeetPreparer.update(
            selectedChoice: transcriptionModels.selectedChoice,
            modelState: transcriptionModels.state(for: .parakeet),
            hasActiveJob: transcriptions.hasActiveJob
        )
    }

    @discardableResult
    func installTranscriptionModel(_ model: DownloadableTranscriptionModel) -> Bool {
        guard !transcriptions.hasActiveJob else {
            transcriptionModels.fail(
                "Finish or cancel the active transcript before installing the speech model.",
                for: model
            )
            return false
        }
        return transcriptionModels.install(model)
    }

    func cancelTranscriptionModelInstall(_ model: DownloadableTranscriptionModel) {
        transcriptionModels.cancelInstall(model)
    }

    func checkTranscriptionModel(_ model: DownloadableTranscriptionModel) {
        transcriptionModels.checkRemoteManifest(model)
    }

    @discardableResult
    func repairTranscriptionModel(_ model: DownloadableTranscriptionModel) -> Bool {
        guard !transcriptions.hasActiveJob else {
            transcriptionModels.fail(
                "Finish or cancel the active transcript before repairing the speech model.",
                for: model
            )
            return false
        }
        return transcriptionModels.repair(model)
    }

    func deleteTranscriptionModel(_ model: DownloadableTranscriptionModel) {
        guard !transcriptions.hasActiveJob else {
            transcriptionModels.fail(
                "Finish or cancel the active transcript before deleting the speech model.",
                for: model
            )
            return
        }

        Task {
            await transcriptions.unloadRuntime()
            transcriptionModels.deleteInstalledModel(model)
        }
    }

    func transcribeDownloadedEpisode(
        _ episode: EpisodeListItemSnapshot,
        downloadRecord: EpisodeDownloadRecord,
        modelContext: ModelContext
    ) {
        guard let localFileURL = downloads.localFileURL(for: downloadRecord),
              downloads.downloadedFileExists(for: downloadRecord)
        else {
            try? downloads.markDownloadedFileMissing(downloadRecord, modelContext: modelContext)
            return
        }

        let reservation: EpisodeTranscriptionWorkCoordinator.LocalReservation
        switch transcriptions.reserveLocalWork(for: episode.episodeID) {
        case .success(let value):
            reservation = value
        case .failure:
            return
        }

        Task {
            await transcribeDownloadedEpisodeResolvingEngine(
                episode,
                downloadRecord: downloadRecord,
                localFileURL: localFileURL,
                localReservation: reservation,
                modelContext: modelContext
            )
        }
    }

    func requestTranscript(for episode: EpisodeListItemSnapshot, modelContext: ModelContext) {
        transcriptionRequests.start(
            episode: episode,
            modelContext: modelContext,
            prepareBackgroundSession: { [weak self] in
                self?.armTranscriptGenerationBackgroundSessionIfNeeded(for: episode)
            }
        )
    }

    func armTranscriptGenerationBackgroundSessionIfNeeded(for episode: EpisodeListItemSnapshot) {
        guard !transcriptionEngineSettings.prefersAppleSpeech
                || generateTranscriptResolver(for: episode).skipsAppleSpeech(
                    podcastLanguageCode: podcastLanguageCode(forPodcastID: episode.podcastID)
                ),
              !transcriptGenerationBackgroundSession.isArmed,
              !adFreePassBackgroundSession.isArmed,
              !remoteTranscriptionBackgroundSession.isArmed,
              !analysisTaskArbiter.isAnalysisCardArmed
        else {
            return
        }

        transcriptGenerationBackgroundSession.arm(episodeTitle: episode.title)
    }

    /// With Accurate selected for a show it covers, Generate either transcribes with it or asks
    /// first, so tiny's state does not hide the tap.
    func generateTranscriptRequiresTinyModel(podcastID: String) -> Bool {
        guard !appleSpeechAssets.isTranscriberAvailable else {
            return false
        }
        return transcriptionModels.selectedChoice != .accurateParakeet
            || !EpisodeTranscriptionPlanResolver.accurateTranscribes(
                podcastLanguageCode: podcastLanguageCode(forPodcastID: podcastID)
            )
    }

    func generateTranscriptQuestion(for episode: EpisodeListItemSnapshot) -> GenerateTranscriptQuestion? {
        guard transcriptionModels.selectedChoice == .accurateParakeet,
              EpisodeTranscriptionPlanResolver.accurateTranscribes(
                  podcastLanguageCode: podcastLanguageCode(forPodcastID: episode.podcastID)
              ),
              generateTranscriptStartsLocalRun(for: episode.episodeID)
        else {
            return nil
        }
        if transcriptionModels.isOperationRunning(for: .parakeet) {
            return .accurateStillDownloading
        }
        return (try? transcriptionModels.installedSummary(for: .parakeet)) == nil ? .downloadAccurate : nil
    }

    /// A Whisper checkpoint resumes on tiny, unasked.
    private func generateTranscriptStartsLocalRun(for episodeID: String) -> Bool {
        if let request = transcriptionRequests.request,
           request.episodeID == episodeID,
           !request.phase.isTerminal {
            return false
        }
        return !transcriptions.isActivelyTranscribing(episodeID: episodeID)
            && transcriptions.resumableCheckpointEngine(for: episodeID) != .whisper
    }

    func dismissTranscriptionRequest(id: UUID) {
        transcriptionRequests.dismiss(id: id)
    }

    func remoteTranscriptionStartPreviewRequestForCurrentEpisode() -> RemoteTranscriptionStartPreviewRequest? {
        guard let episode = currentPlaybackEpisodeSnapshot,
              !transcriptions.hasCompletedTranscript(for: episode.episodeID),
              !remoteTranscription.store.hasActiveRequest
        else {
            return nil
        }

        return RemoteTranscriptionStartPreviewRequest(
            episodeID: episode.episodeID,
            durationSeconds: episode.duration
        )
    }

    @discardableResult
    func confirmRemoteTranscriptionStart(
        _ request: RemoteTranscriptionStartPreviewRequest,
        modelContext: ModelContext
    ) -> RemoteTranscriptionStartConfirmationOutcome {
        remoteTranscription.store.dismissStartPreview(ifMatching: request)
        guard let episode = episodeSnapshot(for: request.episodeID) else {
            return .unavailable(
                message: "This episode is no longer available. Refresh the podcast and try again."
            )
        }

        switch remoteTranscription.start(
            episode: episode,
            modelContext: modelContext,
            prepareBackgroundSession: { [weak self] in
                self?.armRemoteTranscriptionBackgroundSessionIfNeeded(episode: episode)
            }
        ) {
        case .started:
            return .started(episodeID: episode.episodeID)
        case .rejected(let message):
            return .unavailable(
                message: message
            )
        }
    }

    @discardableResult
    func resumeRemoteTranscriptionForCurrentEpisode(
        modelContext: ModelContext
    ) -> RemoteTranscriptionStartConfirmationOutcome {
        guard let episode = currentPlaybackEpisodeSnapshot else {
            return .unavailable(
                message: "This episode is no longer available. Refresh the podcast and try again."
            )
        }
        switch resumeRemoteTranscription(episode: episode, modelContext: modelContext) {
        case .started:
            return .started(episodeID: episode.episodeID)
        case .rejected(let message):
            return .unavailable(message: message)
        }
    }

    @discardableResult
    func resumeRemoteTranscription(
        episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) -> EpisodeRemoteTranscriptionCoordinator.StartOutcome {
        remoteTranscription.resume(
            episode: episode,
            modelContext: modelContext,
            prepareBackgroundSession: { [weak self] in
                self?.armRemoteTranscriptionBackgroundSessionIfNeeded(episode: episode)
            }
        )
    }

    /// Call only from a user's start or resume, after the run exists: launch and activation
    /// re-attach never arm the card.
    private func armRemoteTranscriptionBackgroundSessionIfNeeded(episode: EpisodeListItemSnapshot) {
        guard !remoteTranscriptionBackgroundSession.isArmed else {
            return
        }
        guard !adFreePassBackgroundSession.isArmed,
              !transcriptGenerationBackgroundSession.isArmed,
              !analysisTaskArbiter.isAnalysisCardArmed
        else {
            remoteTranscriptionBackgroundSession.recordRefusedArm(episodeID: episode.episodeID)
            return
        }

        remoteTranscriptionBackgroundSession.arm(episodeID: episode.episodeID, episodeTitle: episode.title)
        requestLocalNotificationAuthorizationIfNeeded()
    }

    private func transcribeDownloadedEpisodeResolvingEngine(
        _ episode: EpisodeListItemSnapshot,
        downloadRecord: EpisodeDownloadRecord,
        localFileURL: URL,
        localReservation: EpisodeTranscriptionWorkCoordinator.LocalReservation,
        modelContext: ModelContext
    ) async {
        defer {
            transcriptions.releaseLocalWork(localReservation)
        }
        let resolver = generateTranscriptResolver(for: episode)
        do {
            let plan = try await resolver.resolve(
                requestedEngine: .productDefault,
                podcastLanguageCode: podcastLanguageCode(forPodcastID: episode.podcastID)
            )
            if plan.runEngine == .appleSpeech {
                requestLocalNotificationAuthorizationIfNeeded()
            }
            transcriptions.startTranscription(
                episode,
                downloadRecord: downloadRecord,
                localFileURL: localFileURL,
                engine: plan.runEngine,
                modelIdentity: plan.modelIdentity,
                languageCode: plan.languageCode,
                runLanguageCode: plan.runLanguageCode,
                localReservation: localReservation,
                modelContext: modelContext
            )
        } catch {
            transcriptions.load(modelContext: modelContext)
            transcriptionModels.fail(error.localizedDescription, for: .whisperTiny)
        }
    }

    func podcastLanguageCode(forPodcastID podcastID: String) -> String? {
        library.podcastCache(for: podcastID)?.languageCode
    }

    private func generateTranscriptResolver(for episode: EpisodeListItemSnapshot) -> EpisodeTranscriptionPlanResolver {
        EpisodeTranscriptionPlanResolver.forGenerate(
            episodeID: episode.episodeID,
            transcriptionModels: transcriptionModels,
            appleSpeechAssets: appleSpeechAssets,
            transcriptionEngineSettings: transcriptionEngineSettings,
            transcriptions: transcriptions
        )
    }

    func improveTranscriptWithAppleSpeech(episodeID: String, modelContext: ModelContext) {
        guard let episode = library.episode(with: episodeID),
              let downloadRecord = downloads.record(for: episodeID),
              downloadRecord.state == .completed,
              let localFileURL = downloads.localFileURL(for: downloadRecord),
              downloads.downloadedFileExists(for: downloadRecord)
        else {
            return
        }

        requestLocalNotificationAuthorizationIfNeeded()
        transcriptImprovement.start(
            episode: episode,
            downloadRecord: downloadRecord,
            localFileURL: localFileURL,
            podcastLanguageCode: podcastLanguageCode(forPodcastID: episode.podcastID),
            modelContext: modelContext
        )
    }

    func cancelEpisodeTranscription(episodeID: String, modelContext: ModelContext) {
        transcriptions.cancelTranscription(episodeID: episodeID, modelContext: modelContext)
    }

    func deleteEpisodeTranscript(episodeID: String, modelContext: ModelContext) {
        adAnalyses.deleteAnalysis(episodeID: episodeID, modelContext: modelContext)
        transcriptAnalyses.deleteAnalysis(episodeID: episodeID, modelContext: modelContext)
        transcriptions.deleteTranscript(episodeID: episodeID, modelContext: modelContext)
    }

    func analyzeEpisodeTranscript(_ document: EpisodeTranscriptDocument, modelContext: ModelContext) {
        adAnalyses.startAnalysis(
            transcript: document,
            transcriptState: transcriptions.record(for: document.episodeID)?.state,
            presentsKeyScreen: true,
            modelContext: modelContext
        )
    }

    func deleteEpisodeAdAnalysis(episodeID: String, modelContext: ModelContext) {
        adAnalyses.deleteAnalysis(episodeID: episodeID, modelContext: modelContext)
    }

    // MARK: - Chapters & Summary (transcript analysis)

    func generateChaptersAndSummary(episodeID: String, modelContext: ModelContext) {
        transcriptAnalysisQueue.generate(episodeID: episodeID, modelContext: modelContext)
    }

    func resumeInterruptedTranscriptAnalyses(modelContext: ModelContext) {
        transcriptAnalysisQueue.resumeInterruptedRuns(modelContext: modelContext)
    }

    func presentChaptersSummaryKeyScreenIfNoRoute() -> Bool {
        guard effectiveAnalysisProvider(for: .chaptersSummary) == nil,
              !AnalysisProvider.allCases.contains(where: analysisKeys.lastReadFailed)
        else {
            return false
        }
        // A used-up trial stays used up; a paused month only while the
        // status is fresh, since the next month lifts it.
        let cached = analysisTrialStatus.status
        let isFresh = analysisTrialStatus.fetchedAt.map {
            (0..<AnalysisTrialStatusCache.timeToLive).contains(Date.now.timeIntervalSince($0))
        } ?? false
        let reason: AnalysisKeyRequiredReason
        if !analysisRoutes.isTrialRouteConfigured {
            reason = .proxyUnavailable
        } else if isFresh, let cached, cached.mode == .trial, cached.monthPaused {
            reason = .trialPaused
        } else if (cached?.trialStatus ?? analysisKeyNotice.trialStatus) == .exhausted {
            reason = .trialExhausted
        } else {
            return false
        }
        presentAnalysisKeyRequired(feature: .chaptersSummary, reason: reason)
        return true
    }

    private func makeChaptersSummaryProducer() -> ChaptersSummaryRunProducer {
        ChaptersSummaryRunProducer(dependencies: ChaptersSummaryRunProducer.Dependencies(
            resolve: { [analysisRoutes] resumingRunID in
                await analysisRoutes.resolve(feature: .chaptersSummary, resumingRunID: resumingRunID)
            },
            runs: analysisRuns,
            makeTransport: { [analysisTransports] resolution, runID, observer throws(AnalysisTransportFactoryError) in
                try analysisTransports.makeTransport(for: resolution, runID: runID, observer: observer)
            },
            session: analysisExecutionSession,
            recordUsage: analysisUsage.record,
            presentKeyRequired: { [weak self] reason in
                self?.presentAnalysisKeyRequired(feature: .chaptersSummary, reason: reason)
            },
            refreshTrialStatus: { [analysisTrialStatus] in
                Task {
                    _ = await analysisTrialStatus.status(forceRefresh: true)
                }
            },
            keyRemoval: { [analysisTransports] runID in
                analysisTransports.keyRemoval(runID: runID)
            }
        ))
    }

    var currentAdFreePassPresentation: EpisodeAdFreePassPresentation {
        if let adFreePassPresentationOverride {
            return adFreePassPresentationOverride
        }

        let episode = currentPlaybackEpisodeSnapshot
        return adFreePass.presentation(
            for: episode,
            downloads: downloads,
            transcriptionModels: transcriptionModels,
            appleSpeechAssets: appleSpeechAssets,
            transcriptions: transcriptions,
            adAnalyses: adAnalyses,
            currentZoneCount: skipZones.currentZoneCount,
            podcastLanguageCode: episode.flatMap { podcastLanguageCode(forPodcastID: $0.podcastID) }
        )
    }

    func startOrContinueAdFreePassForCurrentEpisode(
        modelContext: ModelContext,
        transcriptionEngine: AdFreePassTranscriptionEngine = .productDefault
    ) {
        guard let episode = currentPlaybackEpisodeSnapshot else {
            return
        }

        startAdFreePass(for: episode, modelContext: modelContext, transcriptionEngine: transcriptionEngine)
    }

    /// Returns the episode when the caller must present the mode dialog.
    func startOrContinueAdFreePassForCurrentEpisodeResolvingMode(
        modelContext: ModelContext
    ) -> EpisodeListItemSnapshot? {
        guard let episode = currentPlaybackEpisodeSnapshot else {
            return nil
        }
        switch adFreePass.queueStatus(for: episode.episodeID) {
        case .cloudUnavailable:
            startAdFreePass(for: episode, modelContext: modelContext, mode: .onDevice)
            return nil
        case .remoteParked:
            // Resume re-attaches the parked job; it never asks for a mode.
            adFreePass.resumePausedQueue()
            return nil
        default:
            break
        }
        return startAdFreePassResolvingMode(for: episode, modelContext: modelContext)
            ? episode
            : nil
    }

    /// `presentsKeyScreen` is false only when the app restarts the pass
    /// itself (an environmental resume), so a key-required end stays silent.
    func startAdFreePass(
        for episode: EpisodeListItemSnapshot,
        modelContext: ModelContext,
        transcriptionEngine: AdFreePassTranscriptionEngine = .productDefault,
        mode: AdDetectionMode = .onDevice,
        presentsKeyScreen: Bool = true
    ) {
        adFreePass.enqueue(
            episode: episode,
            origin: .manual,
            context: adFreePassEnqueueContext,
            modelContext: modelContext,
            transcriptionEngine: transcriptionEngine,
            podcastLanguageCode: { [weak self] in self?.podcastLanguageCode(forPodcastID: episode.podcastID) },
            mode: mode,
            presentsKeyScreen: presentsKeyScreen,
            prepareBackgroundSession: { [weak self] in
                self?.armAdFreePassBackgroundSessionIfNeeded(
                    episodeID: episode.episodeID,
                    episodeTitle: episode.title,
                    mode: mode
                )
            },
            refreshSkipZones: { [weak self] in
                await self?.skipZones.zoneCountAfterPass(for: episode) ?? 0
            }
        )
    }

    func detectAdsTapDecision(for episode: EpisodeListItemSnapshot) -> AdDetectionModePromptPolicy.Decision {
        AdDetectionModePromptPolicy(
            storedMode: adDetectionSettings.mode,
            hasAttachedCompletedTranscript: transcriptions.hasCompletedDocument(for: episode.episodeID)
                && isAdAnalysisAttached(for: episode.episodeID),
            isRemoteSurfaceVisible: remoteTranscriptionPurchases.isSurfaceVisible
        ).decision
    }

    /// A failed preference save never blocks the pass: the mode travels explicitly, and the next
    /// tap prompts again.
    func chooseAdDetectionMode(
        _ mode: AdDetectionMode,
        for episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) {
        _ = adDetectionSettings.setMode(mode, modelContext: modelContext)
        startAdFreePass(for: episode, modelContext: modelContext, mode: mode)
    }

    /// Returns true when the caller must present the mode dialog instead.
    func startAdFreePassResolvingMode(
        for episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) -> Bool {
        switch detectAdsTapDecision(for: episode) {
        case .runOnDevice:
            startAdFreePass(for: episode, modelContext: modelContext, mode: .onDevice)
            return false
        case .runCloud:
            startAdFreePass(for: episode, modelContext: modelContext, mode: .cloud)
            return false
        case .prompt:
            return true
        }
    }

    func cancelAdFreePass(for episode: EpisodeListItemSnapshot, modelContext: ModelContext) {
        guard adFreePass.activeEpisodeID == episode.episodeID else {
            adFreePass.removePendingItem(episodeID: episode.episodeID, modelContext: modelContext)
            return
        }

        adFreePass.cancelActivePass()
        if downloads.record(for: episode.episodeID)?.state == .downloading {
            downloads.cancelDownload(episodeID: episode.episodeID, modelContext: modelContext)
        }
    }

    /// Counts only local on-device work: a card whose drain runs a cloud item still on the server
    /// protects nothing here, and the remote transcription card never counts.
    var isProtectingLocalBackgroundWork: Bool {
        let protectsLocalPass = adFreePassBackgroundSession.isProtectingBackgroundExecution
            && !adFreePass.isActiveItemOnServerOnly
        return protectsLocalPass || transcriptGenerationBackgroundSession.isProtectingBackgroundExecution
    }

    /// Read at each decision about unattended queue work, never kept.
    @ObservationIgnored var isLowPowerModeEnabled: @MainActor () -> Bool = {
        ProcessInfo.processInfo.isLowPowerModeEnabled
    }
    /// UIKit's, not a scene's phase: a CarPlay-only launch has no phone scene to report one.
    @ObservationIgnored var applicationState: @MainActor () -> UIApplication.State = {
        UIApplication.shared.applicationState
    }
    @ObservationIgnored var unattendedQueueWorkPlaybackStateOverride: PlaybackState?
    @ObservationIgnored var unattendedQueueWorkObservationTask: Task<Void, Never>?

    func armBackgroundContinuationForActiveQueue() {
        guard adFreePass.queueState == .running,
              !adFreePassBackgroundSession.isArmed,
              let activeItem = adFreePass.activeItem
        else {
            return
        }

        armAdFreePassBackgroundSessionIfNeeded(
            episodeID: activeItem.episodeID,
            episodeTitle: activeItem.episode.title,
            mode: activeItem.mode
        )
        adFreePass.republishCurrentStage()
    }

    /// An activation before the launch restore has loaded the library does nothing; the launch
    /// trigger covers it.
    @discardableResult
    func reattachRemoteJobsIfNeeded(
        modelContext: ModelContext,
        trigger: RemoteJobReattacher.Trigger
    ) -> Task<Void, Never>? {
        guard trigger == .launch || hasStartedPlaybackSurface else {
            return nil
        }
        return remoteJobReattacher.reattachIfNeeded(modelContext: modelContext)
    }

    func restoreAdFreePassQueue(modelContext: ModelContext) {
        adFreePass.restorePersistedQueue(
            resolveEpisode: { [library] episodeID in
                library.episode(with: episodeID)
            },
            context: adFreePassEnqueueContext,
            modelContext: modelContext,
            podcastLanguageCode: { [weak self] podcastID in
                self?.podcastLanguageCode(forPodcastID: podcastID)
            },
            refreshSkipZones: { [weak self] episode in
                await self?.skipZones.zoneCountAfterPass(for: episode) ?? 0
            }
        )
    }

    func resumeEnvironmentalAdFreePassIfNeeded(modelContext: ModelContext) {
        adFreePass.handleForegroundReturn()

        if adFreePass.isQueuePausedForEnvironmentalInterrupt {
            adFreePass.resumeQueueForEnvironmentalAutoResume()
            return
        }
        adFreePass.resumeRemoteParkedQueueIfNeeded()

        guard adFreePass.activeEpisodeID == nil,
              adFreePass.queueState == .idle,
              adFreePass.queueItems.isEmpty,
              let episode = currentPlaybackEpisodeSnapshot,
              transcriptions.hasEnvironmentalInterruptionPending(for: episode.episodeID)
        else {
            return
        }

        startAdFreePass(for: episode, modelContext: modelContext, presentsKeyScreen: false)
    }

    func detectAdsMenuState(for episode: EpisodeListItemSnapshot) -> EpisodeDetectAdsMenuState {
        EpisodeDetectAdsMenuState(
            queueStatus: adFreePass.queueStatus(for: episode.episodeID),
            hasCurrentCompletedAnalysis: adFreePass.hasCurrentCompletedAnalysis(
                for: episode.episodeID,
                transcriptions: transcriptions,
                adAnalyses: adAnalyses
            ),
            isAnalysisAttached: isAdAnalysisAttached(for: episode.episodeID)
        )
    }

    func downloadMenuState(for episode: EpisodeListItemSnapshot) -> EpisodeDownloadMenuState {
        guard let record = downloads.record(for: episode.episodeID) else {
            return .available
        }

        switch record.state {
        case .downloading:
            return .downloading
        case .completed:
            return downloads.downloadedFileExists(for: record) ? .downloaded : .available
        case .paused, .failed, .missing:
            return .available
        }
    }

    func upNextMenuState(for episode: EpisodeListItemSnapshot) -> EpisodeUpNextMenuState {
        EpisodeUpNextMenuState(
            isCurrentEpisode: isCurrentEpisode(episode),
            isQueued: upNextQueue.contains(episodeID: episode.episodeID)
        )
    }

    private func armAdFreePassBackgroundSessionIfNeeded(
        episodeID: String,
        episodeTitle: String,
        mode: AdDetectionMode
    ) {
        guard !adFreePassBackgroundSession.isArmed else {
            return
        }
        guard !transcriptGenerationBackgroundSession.isArmed,
              !remoteTranscriptionBackgroundSession.isArmed,
              !analysisTaskArbiter.isAnalysisCardArmed
        else {
            let holder = transcriptGenerationBackgroundSession.isArmed
                ? "transcriptGeneration"
                : remoteTranscriptionBackgroundSession.isArmed ? "remoteTranscription" : "analysis"
            AdFreePassBackgroundRunLog.record("arm skipped reason=\(holder)HoldsCard episodeID=\(episodeID)")
            recordCloudSessionEvent(.sessionForegroundOnly, episodeID: episodeID, mode: mode)
            return
        }

        adFreePassBackgroundSession.arm(
            episodeTitle: episodeTitle,
            requiresGPU: adFreePass.holdsOnDeviceWork,
            cancellationSource: adFreePass.cancellationSource
        )
        recordCloudSessionEvent(
            adFreePassBackgroundSession.isArmed ? .sessionArmed : .sessionForegroundOnly,
            episodeID: episodeID,
            mode: mode
        )
        requestLocalNotificationAuthorizationIfNeeded()
    }

    private func recordCloudSessionEvent(
        _ kind: RemoteJobDiagnosticEvent.Kind,
        episodeID: String,
        mode: AdDetectionMode
    ) {
        guard mode == .cloud else {
            return
        }
        let store = remoteTranscription.store
        let reference = store.existingReference(for: episodeID, purpose: .adDetection)
        store.diagnostics.record(RemoteJobDiagnosticEvent(
            component: .backgroundSession,
            kind: kind,
            episodeID: episodeID,
            jobID: reference?.jobID,
            clientRequestID: reference?.clientRequestID,
            purpose: .adDetection
        ))
    }

    private func requestLocalNotificationAuthorizationIfNeeded() {
        Task { [adFreePassNotificationCenter] in
            guard await adFreePassNotificationCenter.authorizationStatus() == .notDetermined else {
                return
            }
            await adFreePassNotificationCenter.requestProvisionalAuthorization()
        }
    }

    private func scheduleAdFreePassCompletionNotificationIfNeeded(
        terminal: AdFreePassQueueTerminalOutcome,
        wasCardArmed: Bool
    ) {
        let scheduler = AdFreePassCompletionNotificationScheduler(center: adFreePassNotificationCenter)
        let outcomes = adFreePass.drainOutcomes
        let isSceneActive = isSceneActive
        // A held item is quiet only when no card ended with it: the system
        // posts its own banner for an ended card, and the pause answers it.
        let isHoldingUnattendedItem = adFreePass.isHoldingUnattendedItem && !wasCardArmed
        let jobStore = remoteTranscription.store
        let diagnostics = jobStore.diagnostics
        let parkedHead: (episodeID: String, reference: RemoteTranscriptionJobReference?)? =
            if case .remoteParked = terminal, let head = adFreePass.queueItems.first {
                (head.episodeID, jobStore.existingReference(for: head.episodeID, purpose: .adDetection))
            } else {
                nil
            }
        if case .drained = terminal {
            for outcome in outcomes where outcome.completionDeliveryOwner == .remote {
                diagnostics.record(CompletionDeliveryDecision.suppressed(.remoteOwner).diagnosticEvent(
                    episodeID: outcome.episodeID,
                    reference: nil,
                    purpose: .adDetection
                ))
            }
        }
        Task {
            let decision = await scheduler.scheduleIfNeeded(
                terminal: terminal,
                outcomes: outcomes,
                isSceneActive: isSceneActive,
                isHoldingUnattendedItem: isHoldingUnattendedItem
            )
            if let parkedHead {
                diagnostics.record(decision.diagnosticEvent(
                    episodeID: parkedHead.episodeID,
                    reference: parkedHead.reference,
                    purpose: .adDetection
                ))
            }
        }
    }

    /// The owner comes from the run's own snapshot; a completed or failed run has already cleared
    /// its reference.
    private func scheduleRemoteTranscriptionNotificationIfNeeded(
        episodeID: String,
        phase: RemoteTranscriptionRequestPhase,
        deliveryOwner: JobCompletionDeliveryOwner
    ) {
        let store = remoteTranscription.store
        let scheduler = RemoteTranscriptionNotificationScheduler(center: adFreePassNotificationCenter)
        let episodeTitle = store.activeEpisodeID == episodeID ? store.activeEpisodeTitle : nil
        let reference = store.existingReference(for: episodeID)
        let diagnostics = store.diagnostics
        let isSceneActive = isSceneActive
        remoteTranscriptionDeliveryTask = Task {
            let decision = await scheduler.scheduleIfNeeded(
                phase: phase,
                episodeTitle: episodeTitle,
                deliveryOwner: deliveryOwner,
                isSceneActive: isSceneActive,
                createState: reference?.createState
            )
            diagnostics.record(decision.diagnosticEvent(
                episodeID: episodeID,
                reference: reference,
                purpose: .transcription
            ))
        }
    }

    private func scheduleTranscriptionInterruptedNotificationIfNeeded(
        episodeID: String,
        restoredPriorTranscript: Bool
    ) {
        guard adFreePass.queueStatus(for: episodeID) != .running else {
            return
        }

        let content = TranscriptionInterruptedNotificationContent(
            episodeTitle: library.episode(with: episodeID)?.title,
            restoredPriorTranscript: restoredPriorTranscript
        )
        let scheduler = TranscriptionInterruptedNotificationScheduler(
            center: adFreePassNotificationCenter
        )
        let isSceneActive = isSceneActive
        Task {
            await scheduler.scheduleIfNeeded(
                content: content,
                isSceneActive: isSceneActive
            )
        }
    }

    func refreshPlaybackSkipZonesForCurrentEpisode() {
        skipZones.refreshForCurrentEpisode()
        chapters.refreshForCurrentEpisode()
    }

    func seekCurrentEpisode(
        toChapter chapter: EpisodeChapter,
        in list: PlaybackChapterList,
        modelContext: ModelContext
    ) {
        guard let episode = playback.currentEpisode else {
            return
        }
        let episodeID = episode.id.rawValue

        if case .generated(let transcriptSourceSHA256) = list.source {
            let downloadRecord = downloads.record(for: episodeID)
            let alignment = TranscriptSourceAlignment.resolve(
                documentSHA256: transcriptSourceSHA256,
                trustedDownloadSHA256: downloads.completedSourceIdentity(for: episodeID)?.sha256,
                downloadFileURL: downloadRecord.flatMap(downloads.localFileURL(for:)),
                playerItemURL: playback.currentItemSourceIdentity?.assetURL
            )
            if case .mismatched(canSwitchToTranscribedCopy: true) = alignment,
               let snapshot = episodeSnapshot(for: episodeID) {
                do {
                    try playEpisode(
                        snapshot,
                        at: chapter.startTime,
                        matchingSourceSHA256: transcriptSourceSHA256,
                        presentsNowPlaying: false,
                        autoplay: playback.state == .playing,
                        modelContext: modelContext
                    )
                } catch {
                    lastPlaybackError = error.localizedDescription
                }
                return
            }
        }

        playback.seek(to: chapter.startTime, intent: .chapter)
    }

    func waitForSkipZoneRefresh() async {
        await skipZones.waitForRefresh()
    }

    func waitForChapterRefresh() async {
        await chapters.waitForRefresh()
    }

    func undoLastAutoSkip() {
        skipZones.undoLastAutoSkip()
    }

    func interruptActiveTranscriptionForLifecycleExit(modelContext: ModelContext) {
        guard adFreePass.ownsUnattendedActiveTranscription else {
            transcriptionRequests.prepareForLifecycleExit(modelContext: modelContext)
            return
        }
        guard !unattendedQueueWorkPolicy.allowsUnattendedWork else {
            return
        }
        adFreePass.holdActiveItemForLifecycle(modelContext: modelContext)
    }

    /// A card expiration takes the plain interrupt for every origin: the
    /// session cancels the drain first, which is never a hold.
    func configureBackgroundSessionExpirations(modelContext: ModelContext) {
        adFreePassBackgroundSession.onExpiration = { [weak self] in
            self?.adFreePass.cancelActiveAnalysisRun(reason: .expiration)
            self?.transcriptionRequests.prepareForLifecycleExit(modelContext: modelContext)
        }
        transcriptGenerationBackgroundSession.onExpiration = { [weak self] in
            self?.transcriptionRequests.prepareForLifecycleExit(modelContext: modelContext)
        }
        // The server keeps working: expiration only stops local polling and keeps the reference
        // for Resume.
        remoteTranscriptionBackgroundSession.onExpiration = { [weak self] episodeID in
            guard let self, remoteTranscription.store.activeEpisodeID == episodeID else {
                return nil
            }
            // Park now; hand back the run's unwind and its notification
            // decision, so the session completes the task only after both.
            let run = remoteTranscription.park(exit: .parked)
            return Task { [weak self] in
                await run?.value
                await self?.remoteTranscriptionDeliveryTask?.value
            }
        }
    }

    func deleteDownload(_ record: EpisodeDownloadRecord, modelContext: ModelContext) {
        downloadCleanup.deleteDownload(record, modelContext: modelContext)
    }

    func deleteDownloads(_ records: [EpisodeDownloadRecord], modelContext: ModelContext) {
        downloadCleanup.deleteDownloads(records, modelContext: modelContext)
    }

    func deleteAllDownloads(modelContext: ModelContext) {
        downloadCleanup.deleteAllDownloads(modelContext: modelContext)
    }

    func deleteCompletedDownloads(forPodcastID podcastID: String, modelContext: ModelContext) throws {
        try downloadCleanup.deleteCompletedDownloads(forPodcastID: podcastID, modelContext: modelContext)
    }

    func deleteDownloads(forPodcastID podcastID: String, modelContext: ModelContext) {
        do {
            try downloadCleanup.deleteDownloads(forPodcastID: podcastID, modelContext: modelContext)
        } catch {
            lastPlaybackError = "Unable to delete this podcast's downloads: \(error.localizedDescription)"
        }
    }

    func sweepPlayedDownloadsIfEnabled(modelContext: ModelContext) {
        downloadCleanup.sweepPlayedDownloadsIfEnabled(modelContext: modelContext)
    }

    func deletePlayedDownloads(modelContext: ModelContext) {
        downloadCleanup.deletePlayedDownloads(modelContext: modelContext)
    }

    func removablePlayedDownloadCount() -> Int {
        downloadCleanup.removablePlayedDownloadCount()
    }

    func resolvedPlaybackEpisode(
        for snapshot: EpisodeListItemSnapshot,
        source: EpisodePlaybackSource = .stream,
        modelContext: ModelContext
    ) throws -> Episode {
        var episode = library.domainEpisode(for: snapshot)

        switch source {
        case .stream:
            guard episode.audioURL != nil else {
                throw OpenCastCoreError.missingAudioURL
            }
            if let saved = library.progressRecord(for: snapshot.episodeID), saved.position > 0, !saved.isPlayed,
               let duration = saved.duration,
               duration == 0 || EpisodeProgressRules.isPlayed(position: saved.position, duration: episode.duration) {
                episode.duration = sanitizedDuration(duration)
            }
        case .downloaded(let downloadRecord):
            guard downloadRecord.episodeID == snapshot.episodeID,
                  downloadRecord.podcastID == snapshot.podcastID
            else {
                throw EpisodeDownloadError.invalidDownloadedRecord
            }
            guard downloadRecord.state == .completed else {
                throw EpisodeDownloadError.downloadNotComplete
            }
            guard let localFileURL = downloads.localFileURL(for: downloadRecord),
                  downloads.downloadedFileExists(for: downloadRecord)
            else {
                try downloads.markDownloadedFileMissing(downloadRecord, modelContext: modelContext)
                throw EpisodeDownloadError.missingDownloadedFile
            }
            episode.audioURL = localFileURL
            // Wait for the local asset's duration unless its matching
            // transcript already measured it. RSS can exclude inserted ads.
            episode.duration = nil
            if let transcript = transcriptions.record(for: snapshot.episodeID),
               let duration = sanitizedDuration(transcript.audioDuration),
               TranscriptSourceAlignment.downloadMatchesTranscript(
                   trustedDownloadSHA256: downloads.completedSourceIdentity(for: snapshot.episodeID)?.sha256,
                   documentSHA256: transcript.sourceFileSHA256
               ) {
                episode.duration = duration
            }
        }

        return episode
    }

    @discardableResult
    func flushPlaybackProgress(
        modelContext: ModelContext,
        refreshObservableProgress: Bool = true
    ) -> Bool {
        playbackProgressFlushObserver?()
        guard let episode = playback.currentEpisode else {
            return false
        }
        let heardPosition = playback.positionToSave
        // A restored, untouched episode sits at the smart-resume rewind. Persisting it would walk
        // the synced resume point back on every browse-only open and export to CloudKit each time.
        if let restored = restoredUnplayedPlayback, restored.episodeID == episode.id.rawValue {
            if playback.state != .playing, abs(heardPosition - restored.position) < 1.0 {
                return false
            }
            restoredUnplayedPlayback = nil
        }

        let duration = sanitizedDuration(playback.duration ?? episode.duration)
        let position = sanitizedPosition(heardPosition, duration: duration)
        // A missing stored duration tells library filters to use RSS. An explicit
        // zero keeps that estimate out until the player can measure the recording.
        let savedDuration: TimeInterval?
        if duration == nil, playback.startedWithProgressiveDownload
            || library.progressRecord(for: episode.id.rawValue)?.duration == 0 {
            savedDuration = 0
        } else {
            savedDuration = duration
        }
        let didSave = library.updateProgress(
            episodeID: episode.id.rawValue,
            podcastID: episode.podcastID.rawValue,
            position: position,
            duration: savedDuration,
            modelContext: modelContext,
            refreshObservableProgress: refreshObservableProgress
        )
        if LibraryStore.isPlayed(position: position, duration: duration) {
            playbackRestorePreference.clear(modelContext: modelContext)
        } else {
            playbackRestorePreference.remember(
                episode.id.rawValue,
                sourcePlaylistID: currentPlaylistSourceID,
                modelContext: modelContext
            )
        }
        return didSave
    }

    func restorePreviousPlaybackIfAvailable(modelContext: ModelContext) {
        guard playback.currentEpisode == nil, deferredPlaybackTeardownTask == nil else {
            return
        }

        guard let record = restorableEpisode(modelContext: modelContext) else {
            playbackRestorePreference.clear(modelContext: modelContext)
            currentPlaylistSourceID = nil
            return
        }

        let storedSourcePlaylistID = playbackRestorePreference.storedSourcePlaylistID(modelContext: modelContext)
        do {
            let episode = try resolvedPlaybackEpisode(
                for: record,
                source: preferredPlaybackSource(for: record.episodeID),
                modelContext: modelContext
            )
            let boundaries = playbackEpisodeBoundaries(forPodcastID: record.podcastID)
            let startPosition = boundaries.ordinaryStartPosition(
                library.resumePosition(for: record.episodeID),
                duration: episode.duration
            )
            try loadPlaybackItem(
                episode, at: startPosition, feedDuration: record.duration, boundaries: boundaries, modelContext: modelContext
            )
            restoredUnplayedPlayback = (episodeID: record.episodeID, position: startPosition)
            refreshPlaybackSkipZonesForCurrentEpisode()
            currentPlaylistSourceID = storedSourcePlaylistID
            playbackRestorePreference.remember(
                record.episodeID,
                sourcePlaylistID: storedSourcePlaylistID,
                modelContext: modelContext
            )
        } catch {
            playbackRestorePreference.clear(modelContext: modelContext)
            currentPlaylistSourceID = nil
        }
    }

    func requestNowPlayingPresentation() {
        nowPlayingPresentationRequest += 1
    }

    func requestAddToPlaylist(episodeID: String) {
        addToPlaylistPresentationRequest = AddToPlaylistPresentationRequest(episodeID: episodeID, token: UUID())
    }

    @discardableResult
    func dismissCurrentPlayback(modelContext: ModelContext) -> Bool {
        let hadCurrentEpisode = playback.currentEpisode != nil
        flushPlaybackProgress(modelContext: modelContext)
        dismissNowPlayingAndDiscardFinishedPlayback()
        unloadPlaybackDeferringBookkeeping(modelContext: modelContext)
        return hadCurrentEpisode
    }

    func requestNowPlayingPresentationAfterPrewarm(for episodeID: EpisodeID) {
        Task { [weak self] in
            // Yield so SwiftUI can mount the hidden Now Playing overlay before presenting it.
            await Task.yield()
            guard self?.playback.currentEpisode?.id == episodeID else {
                return
            }

            self?.requestNowPlayingPresentation()
        }
    }

    func requestOnboardingPresentation() {
        onboardingPresentationRequest += 1
    }

    func requestDataNukeConfirmationPresentation() {
        dataNukeConfirmationPresentationRequest += 1
    }

    func requestSettingsPresentation(_ route: SettingsRoute) {
        settingsPresentationRequest = SettingsPresentationRequest(
            sequence: (settingsPresentationRequest?.sequence ?? 0) + 1,
            route: route
        )
    }

    func refreshAnalysisPolicyIfDue() async {
        await analysisPolicy.refreshIfDue()
    }

    func effectiveAnalysisProvider(for feature: AnalysisFeature) -> AnalysisProvider? {
        analysisProviderSelection.effectiveProvider(
            for: feature,
            presences: analysisKeys.presences,
            snapshot: analysisPolicy.snapshot
        )
    }

    func effectiveAnalysisModel(for feature: AnalysisFeature) -> AnalysisModelEntry? {
        analysisProviderSelection.effectiveModel(
            for: feature,
            presences: analysisKeys.presences,
            snapshot: analysisPolicy.snapshot
        )
    }

    /// In this order, so nothing of the builder or the policy is read for a listener without the
    /// flag or a key.
    var isPlaylistBuilderEligible: Bool {
        isPlaylistBuilderEnabled
            && hasPlaylistBuilderKey
            && !analysisProviderSelection.eligibleProviders(
                for: .playlistBuilder,
                presences: analysisKeys.presences,
                snapshot: analysisPolicy.snapshot
            ).isEmpty
            && analysisPolicy.playlistBuilder() != nil
    }

    /// A key saved for a provider the builder can use, whatever the policy holds now.
    var hasPlaylistBuilderKey: Bool {
        analysisKeys.presence(for: .google).isSaved || analysisKeys.presence(for: .openai).isSaved
    }

    var playlistBuilderEntryProvider: AnalysisProvider? {
        isPlaylistBuilderEligible ? effectiveAnalysisProvider(for: .playlistBuilder) : nil
    }

    /// Made on first use, so a listener who never opens the builder never makes it.
    var playlistBuilderConsent: PlaylistBuilderConsentStore {
        if let playlistBuilderConsentStore {
            return playlistBuilderConsentStore
        }
        let store = PlaylistBuilderConsentStore()
        playlistBuilderConsentStore = store
        return store
    }

    func makePlaylistBuilderSession() -> PlaylistBuilderSession {
        let session = PlaylistBuilderSession(PlaylistBuilderSessionDependencies(
            isEnabled: isPlaylistBuilderEnabled,
            library: library,
            playlists: playlists,
            policy: analysisPolicy,
            keys: analysisKeys,
            selection: analysisProviderSelection,
            routes: analysisRoutes,
            transports: analysisTransports,
            usage: analysisUsage,
            consent: playlistBuilderConsent,
            downloadRecords: { [downloads] in downloads.records },
            writeSummary: { [weak self] summary in self?.writePlaylistBuilderSummary(summary) },
            now: { .now }
        ))
        // Made already ended while Delete Data runs, so it reads nothing back from the rows it wipes.
        if isNukingData {
            session.endForDataNuke()
        }
        let sessions = playlistBuilderSessions ?? NSHashTable<PlaylistBuilderSession>.weakObjects()
        sessions.add(session)
        playlistBuilderSessions = sessions
        return session
    }

    /// In order, so a later summary of a run overwrites an earlier one under the same run id; a
    /// write still queued when Delete Data starts is dropped.
    private func writePlaylistBuilderSummary(_ summary: PlaylistBuilderRunSummary) {
        let previous = playlistBuilderSummaryWrite
        let generation = playlistBuilderDataGeneration
        playlistBuilderSummaryWrite = Task {
            await previous?.value
            guard generation == playlistBuilderDataGeneration else {
                return
            }
            await Self.storePlaylistBuilderSummary(summary)
        }
    }

    @concurrent
    private static func storePlaylistBuilderSummary(_ summary: PlaylistBuilderRunSummary) async {
        PlaylistBuilderRunSummaryStore.write(summary)
    }

    private func endPlaylistBuilderSessionsForDataNuke() async {
        playlistBuilderDataGeneration += 1
        for session in playlistBuilderSessions?.allObjects ?? [] {
            session.endForDataNuke()
        }
        playlistBuilderConsentStore?.resetAfterDataNuke()
        await playlistBuilderSummaryWrite?.value
    }

    func cancelAnalysisRuns(onProvider provider: AnalysisProvider) {
        if adAnalyses.activeDirectProvider == provider {
            adAnalyses.cancelActiveRun(reason: .keyRemoved)
        }
        transcriptAnalyses.cancelActiveRun(onProvider: provider)
    }

    func presentAnalysisKeyRequired(feature: AnalysisFeature, reason: AnalysisKeyRequiredReason) {
        guard reason != .customEndpointNeedsTest else { return }
        analysisKeyRequired.present(
            feature: feature,
            trialStatus: reason.trialStatus(lastKnown: analysisTrialStatus.status?.trialStatus ?? analysisKeyNotice.trialStatus)
        )
    }

    func isAnalysisKeyNoticeDue() -> Bool {
        analysisKeyNotice.isNoticeDue(
            hasSavedKey: analysisKeys.hasSavedKey,
            reachability: analysisTrialReachability.state
        )
    }

    func isAnalysisKeyNoticeAwaitingReachability() -> Bool {
        analysisKeyNotice.isAwaitingReachability(
            hasSavedKey: analysisKeys.hasSavedKey,
            reachability: analysisTrialReachability.state
        )
    }

    @discardableResult
    func presentImportedSubscriptionsNotification(feedURLStrings: Set<String>) -> ImportedSubscriptionsNotification? {
        guard !feedURLStrings.isEmpty else {
            return nil
        }

        if let existing = importedSubscriptionsNotification {
            let notification = existing.merging(feedURLStrings: feedURLStrings)
            importedSubscriptionsNotification = notification
            return notification
        }
        importedSubscriptionsNotificationID += 1
        let notification = ImportedSubscriptionsNotification(
            id: importedSubscriptionsNotificationID,
            feedURLStrings: feedURLStrings
        )
        importedSubscriptionsNotification = notification
        return notification
    }

    func refreshLibraryIfStale(modelContext: ModelContext) async {
        guard allowsAutomaticFeedRefresh else {
            return
        }

        await library.refreshAllIfStale(modelContext: modelContext)
    }

    func nukeAllData(modelContext: ModelContext) async throws {
        do {
            try await dataNuke.run(modelContext: modelContext)
        } catch {
            // A run that fails partway has reset the notices and not loaded them again.
            notices.load(modelContext: modelContext)
            throw error
        }
    }

    func clearDataNukeError() {
        dataNuke.clearError()
    }

    /// The analysis-queue cancel must precede the store nuke: the nuke's cancel wakes a drain
    /// suspended on the store's change stream, which would otherwise start a fresh network
    /// analysis mid-nuke.
    private func prepareRuntimeForDataNuke() async {
        // Ahead of the first suspension: dismissing a notice would write into the store being erased.
        notices.resetForDataNuke()
        autoDownloads.cancelPendingWork()
        transcriptionRequests.resetForDataNuke()
        await notificationSettings.deleteInstallIfRegistered()
        library.prepareForDataNuke()
        await transcriptAnalysisQueue.cancelPending()
        await endPlaylistBuilderSessionsForDataNuke()
    }

    @discardableResult
    func markEpisodePlayed(
        _ episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) -> Bool {
        let didSave = library.markEpisodePlayed(episode, modelContext: modelContext)
        _ = upNextQueue.remove(episodeID: episode.episodeID, modelContext: modelContext)
        if isCurrentEpisode(episode) {
            // Mark Played is a playback command too, so unload even when persistence was already
            // complete.
            dismissNowPlayingAndDiscardFinishedPlayback()
            playback.unload()
            playbackRestorePreference.clear(modelContext: modelContext)
            currentPlaylistSourceID = nil
        }
        sweepPlayedDownloadsIfEnabled(modelContext: modelContext)
        return didSave
    }

    @discardableResult
    func clearEpisodeProgress(
        _ episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) -> Bool {
        let didClear = library.clearProgress(for: episode, modelContext: modelContext)
        guard didClear else {
            return false
        }

        if isCurrentEpisode(episode) {
            playback.seek(to: 0)
            playbackRestorePreference.clear(modelContext: modelContext)
        }
        return true
    }

    @discardableResult
    func toggleEpisodePlayed(
        _ episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) -> Bool {
        if library.progressRecord(for: episode.episodeID)?.isPlayed == true {
            clearEpisodeProgress(episode, modelContext: modelContext)
        } else {
            markEpisodePlayed(episode, modelContext: modelContext)
        }
    }

    @discardableResult
    func markAllEpisodesPlayed(
        forPodcastID podcastID: String,
        modelContext: ModelContext
    ) -> Bool {
        let didSave = library.markAllPlayed(forPodcastID: podcastID, modelContext: modelContext)
        _ = upNextQueue.removeAll(forPodcastID: podcastID, modelContext: modelContext)
        if playback.currentEpisode?.podcastID.rawValue == podcastID {
            dismissNowPlayingAndDiscardFinishedPlayback()
            playback.unload()
            playbackRestorePreference.clear(modelContext: modelContext)
            currentPlaylistSourceID = nil
        }
        sweepPlayedDownloadsIfEnabled(modelContext: modelContext)
        return didSave
    }

    /// Archiving is Inbox membership, not a listen: the current episode keeps playing, and nothing
    /// here unloads playback or sweeps downloads.
    @discardableResult
    func archiveEpisode(
        _ episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) -> Bool {
        guard library.archive(episode, modelContext: modelContext) else {
            return false
        }
        _ = upNextQueue.remove(episodeID: episode.episodeID, modelContext: modelContext)
        return true
    }

    @discardableResult
    func unarchiveEpisode(
        _ episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) -> Bool {
        library.unarchive(episode, modelContext: modelContext)
    }

    func archivableEpisodes(_ episodes: [EpisodeListItemSnapshot]) -> [EpisodeListItemSnapshot] {
        let archivedEpisodeIDs = library.archivedEpisodeIDs
        return episodes.filter { !archivedEpisodeIDs.contains($0.episodeID) }
    }

    func unarchivableEpisodes(_ episodes: [EpisodeListItemSnapshot]) -> [EpisodeListItemSnapshot] {
        let archivedEpisodeIDs = library.archivedEpisodeIDs
        return episodes.filter { archivedEpisodeIDs.contains($0.episodeID) }
    }

    @discardableResult
    func archiveEpisodes(
        _ episodes: [EpisodeListItemSnapshot],
        modelContext: ModelContext
    ) -> Bool {
        let archivable = archivableEpisodes(episodes)
        guard !archivable.isEmpty,
              library.archive(archivable, modelContext: modelContext)
        else {
            return false
        }
        _ = upNextQueue.remove(episodeIDs: Set(archivable.map(\.episodeID)), modelContext: modelContext)
        return true
    }

    @discardableResult
    func unarchiveEpisodes(
        _ episodes: [EpisodeListItemSnapshot],
        modelContext: ModelContext
    ) -> Bool {
        let unarchivable = unarchivableEpisodes(episodes)
        return !unarchivable.isEmpty && library.unarchive(unarchivable, modelContext: modelContext)
    }

    func refreshCurrentPlaybackSettings(modelContext: ModelContext) {
        applyPlaybackSettings(for: playback.currentEpisode, modelContext: modelContext)
    }

    /// The refetch lays a speed another device saved over the live record the library reads; a
    /// plain reapply would miss it.
    func refreshCurrentPlaybackSettingsFromStore(modelContext: ModelContext) {
        if let feedURL = playback.currentEpisode?.podcastID.rawValue {
            let descriptor = FetchDescriptor<SubscriptionRecord>(
                predicate: #Predicate { record in
                    record.feedURL == feedURL
                }
            )
            // A failed refetch reapplies the speed last read.
            _ = try? modelContext.fetch(descriptor)
        }
        refreshCurrentPlaybackSettings(modelContext: modelContext)
    }

    @discardableResult
    func setAppearanceMode(
        _ mode: AppAppearanceMode,
        modelContext: ModelContext
    ) -> Bool {
        appearanceSettings.setMode(mode, modelContext: modelContext)
    }

    @discardableResult
    func setPlaybackRate(
        _ rate: Float,
        modelContext: ModelContext
    ) -> Bool {
        guard let feedURL = playback.currentEpisode?.podcastID.rawValue,
              library.podcastPlaybackRateOverride(forPodcastID: feedURL) != nil
        else {
            return playbackSettings.setPlaybackRate(
                rate,
                modelContext: modelContext,
                playback: playback
            )
        }

        return playbackSettings.setPlaybackRate(
            rate,
            modelContext: modelContext,
            playback: playback,
            persist: { [library] rate, modelContext in
                guard library.setPodcastPlaybackRateOverride(rate, feedURL: feedURL, modelContext: modelContext) else {
                    // The failure surfaces through the playback settings
                    // error; left on the library it would raise the root
                    // Library alert as well.
                    let message = library.lastErrorMessage ?? "Unable to save this show's speed."
                    library.clearLastError()
                    throw PodcastPlaybackRateSaveError(message: message)
                }
            }
        )
    }

    @discardableResult
    func cyclePlaybackRate(modelContext: ModelContext) -> Bool {
        setPlaybackRate(
            PlaybackRateSteps.next(after: playback.rate),
            modelContext: modelContext
        )
    }

    @discardableResult
    func setVoiceBoostMode(
        _ mode: VoiceBoostMode,
        modelContext: ModelContext
    ) -> Bool {
        playbackSettings.setVoiceBoostMode(
            mode,
            episodeID: playback.currentEpisode?.id.rawValue,
            podcastID: playback.currentEpisode?.podcastID.rawValue,
            modelContext: modelContext,
            playback: playback
        )
    }

    @discardableResult
    func setVoiceBoostEnabled(
        _ isEnabled: Bool,
        forEpisodeID episodeID: String,
        podcastID: String?,
        modelContext: ModelContext
    ) -> Bool {
        playbackSettings.setVoiceBoostEnabled(
            isEnabled,
            forEpisodeID: episodeID,
            podcastID: podcastID,
            modelContext: modelContext,
            playback: playback
        )
    }

    @discardableResult
    func setSkipBackwardOption(
        _ option: PlaybackSkipIntervalOption,
        modelContext: ModelContext
    ) -> Bool {
        playbackSettings.setSkipBackwardOption(
            option,
            modelContext: modelContext,
            playback: playback
        )
    }

    @discardableResult
    func setSkipForwardOption(
        _ option: PlaybackSkipIntervalOption,
        modelContext: ModelContext
    ) -> Bool {
        playbackSettings.setSkipForwardOption(
            option,
            modelContext: modelContext,
            playback: playback
        )
    }

    @discardableResult
    func setAutoSkipPromosAndAdsEnabled(
        _ isEnabled: Bool,
        modelContext: ModelContext
    ) -> Bool {
        playbackSettings.setAutoSkipPromosAndAdsEnabled(
            isEnabled,
            modelContext: modelContext,
            playback: playback
        )
    }

    @discardableResult
    func setGlobalPauseShorteningEnabled(
        _ isEnabled: Bool,
        modelContext: ModelContext
    ) -> Bool {
        let podcastID = playback.currentEpisode?.podcastID.rawValue
        return playbackSettings.setPauseShorteningEnabled(
            isEnabled,
            pauseShorteningOverride: podcastID.flatMap(library.podcastPauseShorteningOverride(forPodcastID:)),
            modelContext: modelContext,
            playback: playback
        )
    }

    @discardableResult
    func setPauseShorteningEnabled(
        _ isEnabled: Bool,
        modelContext: ModelContext
    ) -> Bool {
        guard let feedURL = playback.currentEpisode?.podcastID.rawValue,
              library.podcastPlaybackRateOverride(forPodcastID: feedURL) != nil
        else {
            return setGlobalPauseShorteningEnabled(isEnabled, modelContext: modelContext)
        }

        guard library.setPodcastPauseShorteningOverride(
            isEnabled,
            feedURL: feedURL,
            modelContext: modelContext
        ) else {
            library.clearLastError()
            return false
        }
        refreshCurrentPlaybackSettings(modelContext: modelContext)
        return true
    }

    @discardableResult
    func setAutoSkipSound(
        _ sound: SkipSound?,
        modelContext: ModelContext
    ) -> Bool {
        playbackSettings.setAutoSkipSound(
            sound,
            modelContext: modelContext,
            playback: playback
        )
    }

    func loadCustomSkipSound(modelContext: ModelContext) {
        playbackSettings.loadCustomSkipSound(modelContext: modelContext)
    }

    @discardableResult
    func importCustomSkipSound(
        from url: URL,
        modelContext: ModelContext
    ) async throws(CustomSkipSoundImportError) -> Bool {
        try await playbackSettings.importCustomSkipSound(
            from: url,
            modelContext: modelContext,
            playback: playback
        )
    }

    @discardableResult
    func removeCustomSkipSound(modelContext: ModelContext) -> Bool {
        playbackSettings.removeCustomSkipSound(modelContext: modelContext, playback: playback)
    }

    @discardableResult
    func setTapToPlayEnabled(
        _ isEnabled: Bool,
        modelContext: ModelContext
    ) -> Bool {
        playbackSettings.setTapToPlayEnabled(isEnabled, modelContext: modelContext)
    }

    @discardableResult
    func setRequeueInterruptedEpisodeEnabled(
        _ isEnabled: Bool,
        modelContext: ModelContext
    ) -> Bool {
        playbackSettings.setRequeueInterruptedEpisodeEnabled(isEnabled, modelContext: modelContext)
    }

    @discardableResult
    func setSleepTimerPreset(
        _ duration: SleepTimerPresetDuration,
        at index: Int,
        modelContext: ModelContext
    ) -> Bool {
        playbackSettings.setSleepTimerPreset(duration, at: index, modelContext: modelContext)
    }

    @discardableResult
    func setPrivateNoteButtonsEnabled(_ isEnabled: Bool, modelContext: ModelContext) -> Bool {
        playbackSettings.setPrivateNoteButtonsEnabled(isEnabled, modelContext: modelContext)
    }
    func runVoiceBoostDeviceProbeIfNeeded(modelContext: ModelContext) async {
        #if DEBUG
        guard runsVoiceBoostDeviceProbe, !hasRunVoiceBoostDeviceProbe else {
            return
        }

        hasRunVoiceBoostDeviceProbe = true
        await runVoiceBoostDeviceProbe(trigger: "launch", modelContext: modelContext)
        #endif
    }

    #if DEBUG
    func runVoiceBoostDeviceProbe(trigger: String, modelContext: ModelContext) async {
        let report = await VoiceBoostDeviceProbe().run(
            trigger: trigger,
            appModel: self,
            modelContext: modelContext
        )
        updateVoiceBoostDeviceProbeSummary(from: report)
    }

    func writeVoiceBoostDeviceProbeWaitingForActiveReportIfNeeded() {
        guard runsVoiceBoostDeviceProbe, !hasRunVoiceBoostDeviceProbe else {
            return
        }

        do {
            let report = try VoiceBoostDeviceProbe().writeWaitingForActiveReport(appModel: self)
            updateVoiceBoostDeviceProbeSummary(from: report)
        } catch {
            lastPlaybackError = "Unable to write Voice Boost device probe report: \(error.localizedDescription)"
            refreshVoiceBoostDeviceProbeReportStatus()
        }
    }

    private func updateVoiceBoostDeviceProbeSummary(from report: VoiceBoostDeviceProbeReport) {
        lastVoiceBoostDeviceProbeResult = "\(report.trigger): \(report.result)"
        lastVoiceBoostDeviceProbeApplicationState = "\(report.startedApplicationState) to \(report.finishedApplicationState)"
        refreshVoiceBoostDeviceProbeReportStatus()
    }

    private func refreshVoiceBoostDeviceProbeReportStatus() {
        lastVoiceBoostDeviceProbeReportStatus = FileManager.default.fileExists(atPath: VoiceBoostDeviceProbe.reportURL.path)
            ? "Report Written"
            : "Report Missing"
    }
    #endif

    private func resetRuntimeStateAfterDataNuke(modelContext: ModelContext) async {
        // The unload must precede this method's first suspension: the row wipe has just run, and a
        // periodic flush during an earlier suspension would re-insert a progress row it deleted.
        dismissNowPlayingAndDiscardFinishedPlayback()
        playback.unload()
        // Also before the first suspension: a custom skip sound import that
        // resumes after the row wipe must find this reset already counted,
        // or it would save its preferences into the wiped store.
        playbackSettings.resetAfterDataNuke()
        coreStoresHydrated = false
        lastPlaybackError = nil
        lastUpNextError = nil
        lastPlaylistError = nil
        lastUnsubscribeErrorMessage = nil
        playbackRestorePreference.resetAfterDataNuke()
        currentPlaylistSourceID = nil
        library.resetAfterDataNuke()
        // The run journals go before any store reloads: a reload's recovery would otherwise count a
        // deleted run's tokens into the wiped usage.
        analysisRuns.deleteAll()
        await downloads.load(modelContext: modelContext)
        downloadSettings.load(modelContext: modelContext)
        upNextAutoAddSettings.load(modelContext: modelContext)
        transcriptions.load(modelContext: modelContext)
        adAnalyses.load(modelContext: modelContext)
        transcriptAnalysisQueue.resetAfterDataNuke()
        transcriptAnalyses.load(modelContext: modelContext)
        transcriptIntelligence.load(modelContext: modelContext)
        adFreePass.reset()
        upNextQueue.resetAfterDataNuke()
        playlists.resetAfterDataNuke()
        // A legacy copy that had not finished must not be retried on the next launch and bring the
        // wiped playlists back.
        pendingLegacyLocalPlaylists = nil
        playlistMigrationDefaults.set(true, forKey: PlaylistLocalStoreMigration.completedDefaultsKey)
        adFreePassBackgroundSession.reset()
        transcriptGenerationBackgroundSession.reset()
        remoteTranscriptionBackgroundSession.reset()
        analysisTrialStatus.reset()
        transcriptImprovement.resetForDataNuke()
        transcriptionModels.resetAfterDataNuke()
        transcriptionEngineSettings.load(modelContext: modelContext)
        appearanceSettings.load(modelContext: modelContext)
        appIcon.load()
        podcastEpisodeListSettings.load(modelContext: modelContext)
        libraryDisplaySettings.load(modelContext: modelContext)
        playlistDisplaySettings.load(modelContext: modelContext)
        playlists.sortOrder = playlistDisplaySettings.sortOrder
        inboxEpisodeListSettings.load(modelContext: modelContext)
        playlistBuilderConsentStore?.resetAfterDataNuke()
        // Provider keys are Keychain credentials and survive the wipe.
        analysisProviderSelection.load(modelContext: modelContext)
        analysisUsage.load(modelContext: modelContext)
        analysisKeyTier.load(modelContext: modelContext)
        analysisKeyNotice.load(modelContext: modelContext)
        notices.load(modelContext: modelContext)
        recentSearches.load(modelContext: modelContext)
        playbackSettings.load(modelContext: modelContext, playback: playback)
        notificationSettings.resetAfterDataNuke()
        onboardingState.load(modelContext: modelContext)
        coreStoresHydrated = true
        #if DEBUG
        try? FileManager.default.removeItem(at: VoiceBoostDeviceProbe.reportURL)
        lastVoiceBoostDeviceProbeResult = nil
        lastVoiceBoostDeviceProbeApplicationState = nil
        refreshVoiceBoostDeviceProbeReportStatus()
        #endif
        appAttestSuspension.resume()
    }

    private func startSiriMediaUserContextObservation() {
        let library = library
        let discovery = siriMediaDiscovery
        siriMediaUserContextObservationTask = Task {
            var lastPublishedPodcastIDs: Set<String>?
            for await activePodcastIDs in Observations({ library.activePodcastIDs }) {
                guard !Task.isCancelled else {
                    return
                }
                guard activePodcastIDs != lastPublishedPodcastIDs else {
                    continue
                }

                lastPublishedPodcastIDs = activePodcastIDs
                discovery.publishUserContext(subscriptionCount: activePodcastIDs.count)
            }
        }
    }

    private func play(
        _ snapshot: EpisodeListItemSnapshot,
        source: EpisodePlaybackSource,
        startPosition: TimeInterval? = nil,
        presentsNowPlaying: Bool = true,
        autoplay: Bool = true,
        sourcePlaylistID: String? = nil,
        requeuesCurrentEpisode: Bool = true,
        modelContext: ModelContext
    ) throws {
        // Reopening the current episode needs the duration and position from the same save.
        let reselecting = isCurrentEpisode(snapshot)
        if reselecting { flushPlaybackProgress(modelContext: modelContext) }
        let episode = try resolvedPlaybackEpisode(for: snapshot, source: source, modelContext: modelContext)
        if !reselecting { flushPlaybackProgress(modelContext: modelContext) }
        // Read after the flush, which decides whether the interrupted
        // episode counts as played.
        let interruptedEpisode = requeuesCurrentEpisode && playbackSettings.isRequeueInterruptedEpisodeEnabled
            ? interruptedPlaybackEpisode(replacedBy: snapshot)
            : nil
        let interruptedSourcePlaylistID = currentPlaylistSourceID
        nowPlayingProbeMark("play-validated")
        let boundaries = playbackEpisodeBoundaries(forPodcastID: snapshot.podcastID)
        let requestedStartPosition = startPosition ?? library.resumePosition(for: snapshot.episodeID)
        let resolvedStartPosition = startPosition != nil
            ? requestedStartPosition
            : boundaries.ordinaryStartPosition(requestedStartPosition, duration: episode.duration)
        try loadPlaybackItem(
            episode, at: resolvedStartPosition, feedDuration: snapshot.duration, boundaries: boundaries, modelContext: modelContext
        )
        finishedPlaybackPresentation = nil
        // Assigned only once the load succeeds: the flush above remembered
        // the previous episode's pair, and a failed start keeps it.
        currentPlaylistSourceID = sourcePlaylistID
            ?? upNextQueue.items.first { $0.episodeID == snapshot.episodeID }?.sourcePlaylistID
        _ = upNextQueue.remove(episodeID: snapshot.episodeID, modelContext: modelContext)
        if let interruptedEpisode,
           !upNextQueue.enqueueNext(
               interruptedEpisode,
               source: interruptedSourcePlaylistID,
               modelContext: modelContext
           ) {
            lastUpNextError = upNextQueue.consumeLastErrorMessage()
        }
        downloadCleanup.deferPlayedSweep(modelContext: modelContext)
        refreshPlaybackSkipZonesForCurrentEpisode()
        nowPlayingProbeMark("play-loaded")
        playbackRestorePreference.remember(
            snapshot.episodeID,
            sourcePlaylistID: currentPlaylistSourceID,
            modelContext: modelContext
        )
        if autoplay {
            playback.play()
            nowPlayingProbeMark("play-started")
            siriMediaDiscovery.donatePlaybackIfNeeded(for: snapshot)
            if let currentPlaylistSourceID, let playlist = playlist(currentPlaylistSourceID) {
                siriMediaDiscovery.donatePlaylistPlaybackIfNeeded(playlistID: playlist.playlistID, name: playlist.name)
            }
        }
        if presentsNowPlaying {
            requestNowPlayingPresentationAfterPrewarm(for: episode.id)
        }
        autoDetectAdsOnPlayIfQualified(snapshot, modelContext: modelContext)
    }

    private func autoDetectAdsOnPlayIfQualified(
        _ episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) {
        guard library.isAdAutoDetectEnabled(forPodcastID: episode.podcastID),
              AdAutoDetectPlayPolicy.admitsPlay(with: adFreePass.queueStatus(for: episode.episodeID))
        else {
            return
        }

        Task { [weak self] in
            await self?.enqueueAutoDetectAdsOnPlayIfQualified(
                episode,
                modelContext: modelContext
            )
        }
    }

    private func enqueueAutoDetectAdsOnPlayIfQualified(
        _ episode: EpisodeListItemSnapshot,
        modelContext: ModelContext
    ) async {
        let hasCurrentCompletedAnalysis = await adFreePass.currentCompletedAnalysisVerdict(
            for: episode.episodeID,
            transcriptions: transcriptions,
            adAnalyses: adAnalyses
        )
        // A detached transcript is not the one the pass will analyse: it
        // transcribes the download again and checks the retained replay
        // failure over that new transcript instead.
        var isReplaySuppressed = false
        if isAdAnalysisAttached(for: episode.episodeID),
           let transcript = try? await transcriptions.loadDocument(for: episode.episodeID) {
            do { isReplaySuppressed = try await adAnalyses.automaticReplayError(for: transcript) != nil }
            catch { isReplaySuppressed = true }
        }
        let policy = AdAutoDetectPlayPolicy(
            isAutoDetectEnabled: library.isAdAutoDetectEnabled(forPodcastID: episode.podcastID),
            hasCurrentCompletedAnalysis: hasCurrentCompletedAnalysis,
            isAnalysisAttached: isAdAnalysisAttached(for: episode.episodeID),
            queueStatus: adFreePass.queueStatus(for: episode.episodeID),
            isReplaySuppressed: isReplaySuppressed
        )
        guard policy.shouldEnqueue else {
            return
        }

        // Auto passes never arm the background session; continuation requires an explicit tap.
        adFreePass.enqueue(
            episode: episode,
            origin: .auto,
            context: adFreePassEnqueueContext,
            modelContext: modelContext,
            podcastLanguageCode: { [weak self] in self?.podcastLanguageCode(forPodcastID: episode.podcastID) },
            mode: adDetectionSettings.mode ?? .onDevice,
            refreshSkipZones: { [weak self] in
                await self?.skipZones.zoneCountAfterPass(for: episode) ?? 0
            }
        )
    }

    private func loadPlaybackItem(
        _ episode: Episode, at position: TimeInterval, feedDuration: TimeInterval?,
        boundaries: PlaybackEpisodeBoundaries, modelContext: ModelContext
    ) throws {
        applyPlaybackSettings(for: episode, replacingCurrentItem: true, modelContext: modelContext)
        try playback.load(
            episode,
            startPosition: position,
            boundaries: boundaries,
            progressiveDownload: mp3Stream(for: episode),
            feedDuration: feedDuration,
            pauseShorteningEnabled: playbackSettings.isPauseShorteningEnabled
        )
    }

    private func applyPlaybackSettings(for episode: Episode?, replacingCurrentItem: Bool = false, modelContext: ModelContext) {
        let podcastID = episode?.podcastID.rawValue
        playbackSettings.load(
            episodeID: episode?.id.rawValue,
            podcastID: podcastID,
            rateOverride: podcastID.flatMap(library.podcastPlaybackRateOverride(forPodcastID:)),
            pauseShorteningOverride: podcastID.flatMap(library.podcastPauseShorteningOverride(forPodcastID:)),
            replacingCurrentItem: replacingCurrentItem,
            modelContext: modelContext,
            playback: playback
        )
    }

    func playbackEpisodeBoundaries(forPodcastID podcastID: String) -> PlaybackEpisodeBoundaries {
        let settings = library.podcastPlaybackSkipSettings(forPodcastID: podcastID)
        return PlaybackEpisodeBoundaries(
            skipIntroSeconds: settings.skipIntroSeconds,
            skipOutroSeconds: settings.skipOutroSeconds
        )
    }

    private func interruptedPlaybackEpisode(
        replacedBy snapshot: EpisodeListItemSnapshot
    ) -> EpisodeListItemSnapshot? {
        guard let current = currentPlaybackEpisodeSnapshot,
              current.episodeID != snapshot.episodeID,
              library.progressRecord(for: current.episodeID)?.isPlayed != true
        else {
            return nil
        }
        return current
    }

    var currentPlaybackEpisodeSnapshot: EpisodeListItemSnapshot? {
        guard let episode = playback.currentEpisode else {
            return nil
        }

        if let snapshot = library.episode(with: episode.id.rawValue) {
            return snapshot
        }

        return EpisodeListItemSnapshot(episode: episode)
    }

    private func isCurrentEpisode(_ episode: EpisodeListItemSnapshot) -> Bool {
        playback.currentEpisode?.id.rawValue == episode.episodeID
    }

    private func restorableEpisode(modelContext: ModelContext) -> EpisodeListItemSnapshot? {
        guard let episodeID = playbackRestorePreference.storedEpisodeID(modelContext: modelContext),
              let episode = library.episode(with: episodeID),
              library.canRestorePlayback(for: episode)
        else {
            return nil
        }

        return episode
    }

    private static func defaultPodcastDirectoryService(
        httpClient: any OpenCastHTTPClient
    ) -> any PodcastDirectoryService {
        let apple = ITunesPodcastDirectoryService(httpClient: httpClient)
        let configuration = PodcastDirectoryBackendConfiguration.current
        guard configuration.isEnabled else {
            return apple
        }
        return CompositePodcastDirectoryService(
            apple: apple,
            podcastIndex: PodcastIndexWorkerDirectoryService(
                baseURL: configuration.workerBaseURL,
                httpClient: httpClient
            )
        )
    }
}
