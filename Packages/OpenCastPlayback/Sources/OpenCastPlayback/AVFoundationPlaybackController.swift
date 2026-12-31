@preconcurrency import AVFoundation
import Foundation
import Observation
import OpenCastCore
import OpenCastVoiceBoost
import os
#if os(iOS)
import UIKit
#endif

typealias VoiceBoostAudioTapFactory = (
    VoiceBoostConfiguration,
    VoiceBoostAudioTapDiagnostics?
) throws -> VoiceBoostAudioTap

public typealias PlaybackRateChangeRequestHandler = @MainActor (Float) -> Void
public typealias PlaybackEpisodeFinishedHandler = @MainActor (Episode, PlaybackCompletionPolicy) -> Void
public typealias PlaybackNextTrackHandler = @MainActor () -> Void

@Observable
public final class AVFoundationPlaybackController {
    private static let autoSkipSettleTolerance: TimeInterval = 0.05
    private static let skipZoneBoundaryLatenessLimit: TimeInterval = 0.25
    // A zone no longer than this is left to the tick, or it could be skipped twice:
    //   its boundary skips it while a tick sampled within the settling allowance of its end waits
    //   an evaluation outside the zone ends the disarm, and the waiting tick is a fresh entry
    private static let shortestObservedSkipZoneLength = skipZoneBoundaryLatenessLimit + autoSkipSettleTolerance
    private static let sleepTimerRearmWindow: TimeInterval = 5 * 60
    private static let logger = Logger(
        subsystem: "OpenCastPlayback",
        category: "AVFoundationPlaybackController"
    )

    public private(set) var snapshot = PlaybackSnapshot()
    /// Bumps on every player-item install and on `unload()`. State derived from the item keys on
    /// it, so it never outlives that item.
    public private(set) var currentItemGeneration = 0
    public private(set) var currentEpisode: Episode?
    public private(set) var state: PlaybackState = .idle
    public private(set) var position: TimeInterval = 0
    public private(set) var duration: TimeInterval?
    /// The scrubber can use a provisional duration. It must never finish or clamp playback.
    public private(set) var presentationDuration: TimeInterval?
    @ObservationIgnored public private(set) var streamFeedDuration: TimeInterval?
    public private(set) var chapterRevision = 0
    @ObservationIgnored public private(set) var chapterSourceGeneration = 0
    @ObservationIgnored private var embeddedChapters: [EpisodeChapter] = []
    public private(set) var progress: Double = 0
    public private(set) var progressBoundaryID = 0
    /// Advances even when a command leaves the state unchanged, so a temporary
    /// pause can yield to a later remote pause, route change, or sleep timer.
    @ObservationIgnored public private(set) var playbackIntentRevision: UInt64 = 0
    public private(set) var rate: Float = 1
    public private(set) var sleepTimerEndsAt: Date?
    public private(set) var sleepTimerMode = PlaybackSleepTimerMode.off
    public private(set) var skipZones: [PlaybackSkipZone] = []
    public private(set) var lastAutoSkipEvent: PlaybackAutoSkipEvent?
    public private(set) var skipBackwardInterval: TimeInterval = PlaybackSkipInterval.backward
    public private(set) var skipForwardInterval: TimeInterval = PlaybackSkipInterval.forward
    public private(set) var playbackDiagnosticsText = ""
    public private(set) var isPauseShorteningEnabled = false
    /// `currentEpisode` and `position` for readers off the main thread.
    public nonisolated let playheadMirror = PlaybackPlayheadMirror()

    @ObservationIgnored private var player = AVPlayer()
    /// Set when media services reset under the player, until it is replaced: an orphaned
    /// player never readies another item.
    @ObservationIgnored private var isPlayerOrphaned = false
    /// Reads the item too: its failure can be waiting behind the main-actor hop of its callback.
    private var needsNewPlayer: Bool {
        isPlayerOrphaned || PlaybackFailureRecoveryPolicy.isMediaServicesReset(player.currentItem?.error)
    }
    /// While it is set it plays the current item, and `player` has none.
    @ObservationIgnored private var pauseShorteningEngine: (any PauseShorteningPlaying)?
    @ObservationIgnored private var hasPauseShorteningFailed = false
    @ObservationIgnored public private(set) var startedWithProgressiveDownload = false
    @ObservationIgnored private var mp3StreamURL: URL?
    public private(set) var didTimeOutProgressiveStartup = false
    @ObservationIgnored public private(set) var progressiveDownload: ProgressiveMP3Download?
    @ObservationIgnored private var progressiveStartup: Task<Void, Never>?
    #if os(iOS)
    @ObservationIgnored private var fallbackTask: UIBackgroundTaskIdentifier = .invalid
    #endif
    @ObservationIgnored private var promotedDurationTask: Task<Void, Never>?
    @ObservationIgnored private let mediaSession: SystemPlaybackMediaSession
    @ObservationIgnored private var timeObserver: PlayerTimeObserver?
    @ObservationIgnored private var outroBoundaryObserver: PlayerTimeObserver?
    @ObservationIgnored private var outroBoundaryCutoff: TimeInterval?
    @ObservationIgnored private var skipZoneBoundaryObservers: [PlayerTimeObserver] = []
    @ObservationIgnored private var skipZoneBoundaryGeneration = 0
    @ObservationIgnored private var seeksInFlight = 0
    @ObservationIgnored private var latestSeekIntent = PlaybackSeekIntent.restore
    @ObservationIgnored private var currentItemObservationGeneration = 0
    @ObservationIgnored private var mediaClockObservers: [UUID: PlayerTimeObserver] = [:]
    @ObservationIgnored private var mediaClockIntervals: [UUID: TimeInterval] = [:]
    @ObservationIgnored private var mediaClockContinuations: [UUID: AsyncStream<PlaybackMediaClockSample>.Continuation] = [:]
    @ObservationIgnored private var mediaClockTimers: [UUID: any DispatchSourceTimer] = [:]
    @ObservationIgnored private var publishedPosition: (position: TimeInterval, at: ContinuousClock.Instant, duration: TimeInterval?)?
    @ObservationIgnored private var currentItemEndObserver: NSObjectProtocol?
    @ObservationIgnored private var currentItemPlaybackStalledObserver: NSObjectProtocol?
    @ObservationIgnored private var currentItemDurationObservation: NSKeyValueObservation?
    @ObservationIgnored private var currentItemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var currentItemLikelyToKeepUpObservation: NSKeyValueObservation?
    @ObservationIgnored private var currentItemBufferEmptyObservation: NSKeyValueObservation?
    @ObservationIgnored private var playerTimeControlStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var audioSessionInterruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var audioSessionRouteChangeObserver: NSObjectProtocol?
    @ObservationIgnored private var audioSessionMediaServicesResetObserver: NSObjectProtocol?
    @ObservationIgnored private var currentVoiceBoostTap: VoiceBoostAudioTap?
    @ObservationIgnored private var pendingVoiceBoostContinuationState: VoiceBoostContinuationState?
    @ObservationIgnored private var voiceBoostTrackLoadTask: Task<Void, Never>?
    @ObservationIgnored private let voiceBoostTapDiagnostics: VoiceBoostAudioTapDiagnostics?
    @ObservationIgnored private let voiceBoostAudioTapFactory: VoiceBoostAudioTapFactory
    @ObservationIgnored private let skipCuePlayerFactory: PlaybackSkipCuePlayerFactory
    @ObservationIgnored private var autoSkipCueURL: URL?
    /// Exists only while `isAudioSessionActive`: built inside the held
    /// session, dropped whenever the session is released or lost.
    @ObservationIgnored private var autoSkipCue: (any PlaybackSkipCuePlaying)?
    @ObservationIgnored private var previewCue: (any PlaybackSkipCuePlaying)?
    @ObservationIgnored private var previewCueGeneration = 0
    /// Set only while an acquisition for the current preview generation is
    /// in flight; a stale one is let run, never cancelled.
    @ObservationIgnored private var previewCueActivationTask: Task<Void, Never>?
    /// The preview acquired the session and still owes its release. An
    /// episode activation that succeeds takes the session over and clears
    /// this; one that is cancelled or fails leaves the release owed.
    @ObservationIgnored private var previewCueOwnsAudioSession = false
    @ObservationIgnored private let audioSessionActivation: PlaybackAudioSessionActivation
    @ObservationIgnored private let audioSessionDeactivation: PlaybackAudioSessionDeactivation
    @ObservationIgnored private var voiceBoostConfiguration = VoiceBoostConfiguration.default
    @ObservationIgnored var isAudioSessionActive = false
    @ObservationIgnored private var audioSessionActivationTask: Task<Void, Never>?
    @ObservationIgnored private var audioSessionActivationGeneration = 0
    @ObservationIgnored private var audioSessionDeactivationTask: Task<Void, Never>?
    @ObservationIgnored private var isPlaybackRequested = false
    @ObservationIgnored private var shouldResumeAfterInterruption = false
    @ObservationIgnored private var sleepTimerTask: Task<Void, Never>?
    @ObservationIgnored private var expiredSleepTimerMode: PlaybackSleepTimerMode?
    @ObservationIgnored private var sleepTimerRearmDeadline: Date?
    @ObservationIgnored private var remotePlaybackRateChangeHandler: PlaybackRateChangeRequestHandler?
    @ObservationIgnored private var episodeFinishedHandler: PlaybackEpisodeFinishedHandler?
    @ObservationIgnored private var nextTrackHandler: PlaybackNextTrackHandler?
    @ObservationIgnored private var hasQueuedNextEpisode = false
    @ObservationIgnored private var playbackPositionProtection = PlaybackPositionProtection()
    @ObservationIgnored private var playbackAdSkipPolicy = PlaybackAdSkipPolicy()
    @ObservationIgnored private var playbackFailureRecoveryPolicy = PlaybackFailureRecoveryPolicy()
    @ObservationIgnored private var autoSkipEventSequence = 0
    @ObservationIgnored private var pendingAutoSkipTarget: TimeInterval?
    /// Until the downloaded file reports its own duration, the one held is the stream's.
    @ObservationIgnored private var awaitsDownloadDuration = false
    @ObservationIgnored private var episodeBoundaries = PlaybackEpisodeBoundaries.disabled
    @ObservationIgnored private var hasFinishedCurrentEpisode = false
    @ObservationIgnored private var isPlaybackDiagnosticsEnabled = false
    @ObservationIgnored private var playbackDiagnosticsEvents: [String] = []
    @ObservationIgnored private var eventLogHandler: (@MainActor (String) -> Void)?
    @ObservationIgnored private var currentItemLocalFileIdentity: PlaybackLocalFileIdentity?
    @ObservationIgnored var playbackStartBehaviorObserver: ((PlaybackStartBehavior) -> Void)?

    public convenience init(
        voiceBoostTapDiagnostics: VoiceBoostAudioTapDiagnostics? = nil,
        nowPlayingArtworkLoader: (any NowPlayingArtworkLoading)? = nil
    ) {
        self.init(
            voiceBoostTapDiagnostics: voiceBoostTapDiagnostics,
            nowPlayingArtworkLoader: nowPlayingArtworkLoader,
            voiceBoostAudioTapFactory: {
                try VoiceBoostAudioTap(configuration: $0, diagnostics: $1)
            }
        )
    }

    init(
        voiceBoostTapDiagnostics: VoiceBoostAudioTapDiagnostics?,
        nowPlayingArtworkLoader: (any NowPlayingArtworkLoading)? = nil,
        audioSessionActivation: @escaping PlaybackAudioSessionActivation = {
            try await activateSystemPlaybackAudioSession()
        },
        audioSessionDeactivation: @escaping PlaybackAudioSessionDeactivation = {
            try await deactivateSystemPlaybackAudioSession()
        },
        voiceBoostAudioTapFactory: @escaping VoiceBoostAudioTapFactory = {
            try VoiceBoostAudioTap(configuration: $0, diagnostics: $1)
        },
        skipCuePlayerFactory: @escaping PlaybackSkipCuePlayerFactory = {
            let cue = try PlaybackSkipCuePlayer(contentsOf: $0)
            cue.prepare()
            return cue
        }
    ) {
        self.mediaSession = SystemPlaybackMediaSession(
            artworkLoader: nowPlayingArtworkLoader ?? DefaultNowPlayingArtworkLoader()
        )
        self.voiceBoostTapDiagnostics = voiceBoostTapDiagnostics
        self.voiceBoostAudioTapFactory = voiceBoostAudioTapFactory
        self.skipCuePlayerFactory = skipCuePlayerFactory
        self.audioSessionActivation = audioSessionActivation
        self.audioSessionDeactivation = audioSessionDeactivation
        configurePlayer()
        installAudioSessionObservers()
        installRemoteCommands()
    }

    isolated deinit {
        endFallbackTask()
        for observer in mediaClockObservers.values {
            player.removeTimeObserver(observer.token)
        }
        mediaClockObservers.removeAll()
        for continuation in mediaClockContinuations.values {
            continuation.finish()
        }
        mediaClockContinuations.removeAll()
        removeCurrentItemObservations()
        retirePauseShorteningEngine()
        playerTimeControlStatusObservation?.invalidate()
        removeAudioSessionObservers()
        voiceBoostTrackLoadTask?.cancel()
        audioSessionActivationTask?.cancel()
        previewCueActivationTask?.cancel()
        sleepTimerTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentVoiceBoostTap = nil
        dropAutoSkipCue()
        previewCue?.stop()
        mediaSession.clear()
        #if os(iOS) || os(tvOS) || os(visionOS)
        if isAudioSessionActive || previewCueOwnsAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    public func load(
        _ episode: Episode,
        startPosition: TimeInterval = 0,
        boundaries: PlaybackEpisodeBoundaries = .disabled,
        progressiveDownload: ProgressiveMP3Download? = nil,
        feedDuration: TimeInterval? = nil,
        pauseShorteningEnabled: Bool? = nil
    ) throws {
        guard let audioURL = episode.audioURL else {
            throw OpenCastCoreError.missingAudioURL
        }

        playbackIntentRevision &+= 1
        if needsNewPlayer {
            installNewPlayer()
        }
        removeCurrentItemObservations()
        retirePauseShorteningEngine()
        if let pauseShorteningEnabled {
            isPauseShorteningEnabled = pauseShorteningEnabled
        }
        hasPauseShorteningFailed = false
        playbackPositionProtection.clear()
        voiceBoostTrackLoadTask?.cancel()
        voiceBoostTrackLoadTask = nil
        isPlaybackRequested = false
        shouldResumeAfterInterruption = false
        // A cue from the previous episode's last skip must not run into this one.
        silenceAutoSkipCue()
        clearExpiredSleepTimerRearm()
        playbackFailureRecoveryPolicy.reset()
        playbackAdSkipPolicy.setZones([])
        autoSkipEventSequence = 0
        lastAutoSkipEvent = nil
        pendingAutoSkipTarget = nil
        awaitsDownloadDuration = false
        episodeBoundaries = boundaries
        hasFinishedCurrentEpisode = false
        if sleepTimerMode == .endOfEpisode {
            clearSleepTimer()
        }

        var episode = episode
        streamFeedDuration = finitePositive(episode.duration) ?? finitePositive(feedDuration)
        mp3StreamURL = nil
        if progressiveDownload?.isStreaming == true, progressiveDownload?.sourceURL == audioURL,
           boundaries.skipOutroSeconds == 0, !audioURL.isFileURL {
            mp3StreamURL = audioURL
        }
        if #available(macOS 27, iOS 27, *), isPauseShorteningEnabled, startPosition == 0 || mp3StreamURL != nil,
           boundaries.skipOutroSeconds == 0, !audioURL.isFileURL, progressiveDownload?.sourceURL == audioURL {
            self.progressiveDownload = progressiveDownload
            // RSS durations can exclude inserted ads. A progress flush must not finish the episode early.
            episode.duration = nil
        }
        didTimeOutProgressiveStartup = false
        startedWithProgressiveDownload = self.progressiveDownload != nil
        let episodeDuration = finitePositive(episode.duration)
        let initialPosition = clampPlaybackPosition(startPosition, to: episodeDuration)
        replaceSnapshot(PlaybackSnapshot(
            state: .loading,
            currentEpisode: episode,
            position: initialPosition,
            duration: episodeDuration,
            rate: snapshot.rate,
            sleepTimerEndsAt: snapshot.sleepTimerEndsAt,
            progressBoundaryID: snapshot.progressBoundaryID
        ))

        installCurrentItem(audioURL: audioURL)

        if snapshot.position > 0 {
            seekPlayer(to: snapshot.position, mode: .restoredPosition)
        }

        snapshot.state = .paused
        if snapshot.position == 0 {
            evaluateAutoSkip(
                previousPosition: -Double.ulpOfOne,
                position: 0,
                cause: .playStart
            )
        }
        recordDiagnosticsEvent("loaded episode start=\(diagnosticsTime(snapshot.position)) url=\(audioURL.absoluteString)")
        publishPlaybackState()
    }

    public func updateVoiceBoostConfiguration(_ configuration: VoiceBoostConfiguration) {
        let wasEnabled = voiceBoostConfiguration.isEnabled
        voiceBoostConfiguration = configuration
        pauseShorteningEngine?.updateVoiceBoost(configuration)
        if !configuration.isEnabled {
            voiceBoostTrackLoadTask?.cancel()
            voiceBoostTrackLoadTask = nil
        }
        if let currentVoiceBoostTap {
            currentVoiceBoostTap.update(configuration: configuration)
            if configuration.isEnabled, !wasEnabled,
               let currentItem = player.currentItem,
               currentItem.audioMix?.inputParameters.first?.trackID == kCMPersistentTrackID_Invalid,
               let asset = currentItem.asset as? AVURLAsset {
                scheduleTrackBoundVoiceBoostTapInstall(for: currentItem, asset: asset)
            }
        } else if configuration.isEnabled, let currentItem = player.currentItem {
            installVoiceBoostTap(on: currentItem, continuationState: pendingVoiceBoostContinuationState)
            if let asset = currentItem.asset as? AVURLAsset {
                scheduleTrackBoundVoiceBoostTapInstall(for: currentItem, asset: asset)
            }
        }
    }

    private func refreshChapterSource(preservingChapters: Bool = false) {
        if !preservingChapters {
            chapterSourceGeneration = currentItemGeneration
            embeddedChapters = []
        }
        chapterRevision += 1
    }

    public func loadCurrentItemChapters() async throws -> [EpisodeChapter] {
        if !embeddedChapters.isEmpty { return embeddedChapters }
        if progressiveDownload != nil, pauseShorteningEngine?.asset.url.isFileURL != true {
            return []
        }
        guard let asset = pauseShorteningEngine?.asset ?? player.currentItem?.asset else {
            return []
        }
        let generation = currentItemGeneration
        let chapters = try await AVAssetChapterReader.chapters(in: asset)
        guard currentItemGeneration == generation, !Task.isCancelled else { return [] }
        embeddedChapters = chapters
        return chapters
    }

    /// Replaces this episode's audio without starting a new listening session.
    @discardableResult
    public func useDownloadedAudio(at fileURL: URL, for episodeID: EpisodeID) -> Bool {
        guard fileURL.isFileURL,
              var episode = snapshot.currentEpisode,
              episode.id == episodeID
        else {
            return false
        }
        let fileIdentity = PlaybackLocalFileIdentity(at: fileURL)
        guard currentItemSourceIdentity?.assetURL.standardizedFileURL != fileURL.standardizedFileURL
            || currentItemLocalFileIdentity != fileIdentity
        else {
            return false
        }

        episode.audioURL = fileURL
        mp3StreamURL = nil
        snapshot.currentEpisode = episode
        hasPauseShorteningFailed = false
        playbackFailureRecoveryPolicy.reset()
        playbackAdSkipPolicy.setZones([])
        snapshot.skipZones = []
        lastAutoSkipEvent = nil
        pendingAutoSkipTarget = nil
        if let fileIdentity, progressiveDownload?.completedIdentity == fileIdentity, let pauseShorteningEngine {
            currentItemLocalFileIdentity = fileIdentity
            let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            pauseShorteningEngine.asset = asset
            // Chapters and source identity change, but the running renderer keeps its callbacks.
            currentItemGeneration += 1
            refreshChapterSource()
            setBoundaries(of: pauseShorteningEngine)
            if pauseShorteningEngine.duration == nil {
                measurePromotedDuration(of: asset, identity: fileIdentity)
            }
            publishPlaybackState()
            recordDiagnosticsEvent("adopted completed progressive download")
            return true
        }
        guard rebuildCurrentItem() else {
            return false
        }
        awaitsDownloadDuration = true

        if isPlaybackRequested {
            if isAudioSessionActive {
                requestPlaybackForCurrentItem()
            } else {
                beginAudioSessionActivation()
            }
        } else {
            snapshot.state = .paused
            publishPlaybackState()
        }
        recordDiagnosticsEvent("switched to downloaded audio at \(diagnosticsTime(snapshot.position))")
        return true
    }

    private func measurePromotedDuration(of asset: AVURLAsset, identity: PlaybackLocalFileIdentity) {
        let generation = currentItemObservationGeneration
        promotedDurationTask = Task { [weak self] in
            guard let duration = try? await asset.load(.duration), !Task.isCancelled,
                  let self, currentItemObservationGeneration == generation,
                  pauseShorteningEngine?.duration == nil, PlaybackLocalFileIdentity(at: asset.url) == identity else {
                return
            }
            handleObservedDuration(duration.seconds, observationGeneration: generation)
        }
    }

    public func setVoiceBoostEnabled(_ isEnabled: Bool) {
        var configuration = voiceBoostConfiguration
        configuration.isEnabled = isEnabled
        updateVoiceBoostConfiguration(configuration)
    }

    public func setPauseShorteningEnabled(_ isEnabled: Bool) {
        guard isPauseShorteningEnabled != isEnabled else {
            return
        }

        isPauseShorteningEnabled = isEnabled
        if isEnabled, mp3StreamURL != nil { hasPauseShorteningFailed = false }
        // A deleted download plays on from the file it has open, and a rebuild could not open it.
        guard let audioURL = snapshot.currentEpisode?.audioURL,
              shortensPauses(in: audioURL) != (pauseShorteningEngine != nil),
              !audioURL.isFileURL || FileManager.default.fileExists(atPath: audioURL.path)
        else {
            return
        }

        let sameRecording = !audioURL.isFileURL || currentItemLocalFileIdentity == PlaybackLocalFileIdentity(at: audioURL)
        if rebuildCurrentItem(preservingChapters: sameRecording) {
            continueAfterRebuild()
        }
    }

    public func setSkipIntervals(backward: TimeInterval, forward: TimeInterval) {
        guard backward.isFinite, backward > 0, forward.isFinite, forward > 0 else {
            return
        }

        skipBackwardInterval = backward
        skipForwardInterval = forward
        mediaSession.setSkipIntervals(backward: backward, forward: forward)
    }

    public func setSkipZones(_ zones: [PlaybackSkipZone]) {
        guard PlaybackAdSkipPolicy.normalizedZones(zones) != playbackAdSkipPolicy.zones else {
            return
        }
        playbackAdSkipPolicy.setZones(zones)
        refreshSkipZoneBoundaryObservers()
        snapshot.skipZones = playbackAdSkipPolicy.zones
        syncObservableState()

        guard snapshot.currentEpisode != nil,
              !catchUpPosition(with: pauseShorteningEngine?.currentTime)
        else {
            return
        }

        let cause: PlaybackAdSkipPolicy.EvaluationCause = if snapshot.position == 0 {
            .playStart
        } else {
            .seekLanding(.restore)
        }
        evaluateAutoSkip(
            previousPosition: snapshot.position == 0 ? -Double.ulpOfOne : nil,
            position: snapshot.position,
            cause: cause
        )
    }

    public func setAutoSkipEnabled(_ isEnabled: Bool) {
        // Settings are applied again while an episode plays, and judging its position can skip or finish it.
        guard playbackAdSkipPolicy.isEnabled != isEnabled else {
            return
        }

        playbackAdSkipPolicy.setEnabled(isEnabled)
        refreshSkipZoneBoundaryObservers()
        guard isEnabled,
              snapshot.currentEpisode != nil,
              !catchUpPosition(with: pauseShorteningEngine?.currentTime)
        else {
            return
        }

        evaluateAutoSkip(
            previousPosition: nil,
            position: snapshot.position,
            cause: .seekLanding(.restore)
        )
    }

    /// Only the URL is kept until the controller holds the audio session; the player is opened
    /// inside it.
    public func setAutoSkipCue(_ url: URL?) {
        guard url != autoSkipCueURL else {
            return
        }

        autoSkipCueURL = url
        dropAutoSkipCue()
        if url == nil {
            invalidatePreviewCue()
        }
        makeAutoSkipCueIfNeeded()
    }

    /// Plays `url` once. Outside a held session it takes the session as an episode does, without
    /// touching playback state, and releases it when the sound ends unless an episode took it over.
    public func previewAutoSkipCue(_ url: URL) {
        previewCueGeneration += 1
        previewCueActivationTask = nil
        // Ownership is kept across the swap, so one release follows the last sound.
        stopPreviewCue()
        guard !isAudioSessionActive, !previewCueOwnsAudioSession else {
            playPreviewCue(url)
            return
        }

        beginPreviewCueActivation(url)
    }

    public func setPlaybackDiagnosticsEnabled(_ isEnabled: Bool) {
        guard isPlaybackDiagnosticsEnabled != isEnabled else {
            return
        }

        isPlaybackDiagnosticsEnabled = isEnabled
        if isEnabled {
            refreshPlaybackDiagnosticsText()
        } else if !playbackDiagnosticsText.isEmpty {
            playbackDiagnosticsText = ""
        }
    }

    public func setEventLogHandler(_ handler: (@MainActor (String) -> Void)?) {
        eventLogHandler = handler
    }

    public func play() {
        play(source: "api")
    }

    private func play(source: String) {
        guard snapshot.currentEpisode != nil else {
            return
        }

        playbackIntentRevision &+= 1
        let duration = resolvedDuration()
        if hasFinishedCurrentEpisode
            || (duration.map { snapshot.position >= $0 - 0.25 } ?? false)
        {
            let replayPosition = episodeBoundaries.replayPosition(duration: duration)
            currentVoiceBoostTap?.reset()
            // A replay is a programmatic reposition, not a scrub: `.restoredPosition` keeps
            // a pre-roll skip zone armed instead of disarming it.
            seekPlayer(to: replayPosition, mode: .restoredPosition)
            snapshot.position = replayPosition
            hasFinishedCurrentEpisode = false
            markProgressBoundary()
        }

        if !isPlaybackRequested {
            playbackFailureRecoveryPolicy.reset()
        }
        recordDiagnosticsEvent("play requested source=\(source)")
        isPlaybackRequested = true
        if needsCurrentItemRebuildForPlaybackRetry,
           !rebuildCurrentItem()
        {
            return
        }

        rearmExpiredSleepTimerIfNeeded(now: .now)

        guard !isAudioSessionActive else {
            requestPlaybackForCurrentItem()
            return
        }

        beginAudioSessionActivation()
    }

    public func pause() {
        pause(reason: "api")
    }

    private func pause(reason: String) {
        playbackIntentRevision &+= 1
        isPlaybackRequested = false
        shouldResumeAfterInterruption = false
        pausePlayer()
        snapshot.state = snapshot.currentEpisode == nil ? .idle : .paused
        markProgressBoundary()
        recordDiagnosticsEvent("paused reason=\(reason) at \(diagnosticsTime(snapshot.position))")
        publishPlaybackState()
    }

    public func unload() {
        mp3StreamURL = nil
        didTimeOutProgressiveStartup = false
        startedWithProgressiveDownload = false
        playbackIntentRevision &+= 1
        isPlaybackRequested = false
        if snapshot.currentEpisode != nil {
            markProgressBoundary()
        }
        shouldResumeAfterInterruption = false
        invalidateAudioSessionActivation()
        isPlayerOrphaned = needsNewPlayer
        removeCurrentItemObservations()
        retirePauseShorteningEngine()
        voiceBoostTrackLoadTask?.cancel()
        voiceBoostTrackLoadTask = nil
        clearSleepTimer()
        clearExpiredSleepTimerRearm()
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentItemGeneration += 1
        refreshChapterSource()
        streamFeedDuration = nil
        currentVoiceBoostTap = nil
        pendingVoiceBoostContinuationState = nil
        currentItemLocalFileIdentity = nil
        playbackPositionProtection.clear()
        playbackAdSkipPolicy.setZones([])
        autoSkipEventSequence = 0
        lastAutoSkipEvent = nil
        pendingAutoSkipTarget = nil
        awaitsDownloadDuration = false
        episodeBoundaries = .disabled
        hasFinishedCurrentEpisode = false
        recordDiagnosticsEvent("unloaded playback")
        replaceSnapshot(PlaybackSnapshot(rate: snapshot.rate, progressBoundaryID: snapshot.progressBoundaryID))
        mediaSession.clear()
        invalidatePreviewCue()
        deactivateAudioSession()
    }

    public func togglePlayPause() {
        togglePlayPause(source: "api")
    }

    private func togglePlayPause(source: String) {
        recordDiagnosticsEvent("toggle play/pause source=\(source) state=\(snapshot.state.accessibilityDescription)")
        if snapshot.state.showsPauseButton {
            pause(reason: "toggle \(source)")
        } else {
            play(source: "toggle \(source)")
        }
    }

    public func seek(to position: TimeInterval) {
        seek(to: position, intent: .scrub)
    }

    public func seek(to position: TimeInterval, intent: PlaybackSeekIntent) {
        guard snapshot.currentEpisode != nil, position.isFinite else {
            return
        }

        if intent.supersedesTemporaryPause {
            playbackIntentRevision &+= 1
        }
        var clamped = clampedPosition(position)
        // A stream must decode through EOF to verify the last frame, even at the right edge.
        if intent == .scrub, clamped == progressiveDownload?.durationEstimate {
            clamped = max(0, clamped - PauseShorteningFormat.seconds(1))
        }
        currentVoiceBoostTap?.reset()
        seekPlayer(to: clamped, mode: .userInitiated(intent))
        snapshot.position = clamped
        hasFinishedCurrentEpisode = false
        markProgressBoundary()
        recordDiagnosticsEvent("seek requested position=\(diagnosticsTime(clamped)) intent=\(intent)")
        publishPlaybackState()
    }

    public func skip(by interval: TimeInterval) {
        guard !catchUpPosition(with: pauseShorteningEngine?.currentTime) else {
            return
        }
        seek(to: snapshot.position + interval, intent: .skipButton)
    }

    public func setRate(_ rate: Float) {
        snapshot.rate = clampedPlaybackRate(rate)
        if isPlaybackRequested, isAudioSessionActive {
            setPlayerRate(snapshot.rate)
        }
        publishPlaybackState()
    }

    public func setRemotePlaybackRateChangeHandler(
        _ handler: PlaybackRateChangeRequestHandler?
    ) {
        remotePlaybackRateChangeHandler = handler
    }

    public func setEpisodeFinishedHandler(_ handler: PlaybackEpisodeFinishedHandler?) {
        episodeFinishedHandler = handler
    }

    public func setNextTrackHandler(_ handler: PlaybackNextTrackHandler?) {
        nextTrackHandler = handler
    }

    public func setHasQueuedNextEpisode(_ hasQueuedNextEpisode: Bool) {
        guard self.hasQueuedNextEpisode != hasQueuedNextEpisode else {
            return
        }

        self.hasQueuedNextEpisode = hasQueuedNextEpisode
    }

    public func sleepTimerRemaining(at date: Date = .now) -> TimeInterval? {
        switch sleepTimerMode {
        case .off:
            nil
        case .duration:
            snapshot.sleepTimerEndsAt.map { max(0, $0.timeIntervalSince(date)) }
        case .endOfEpisode:
            PlaybackEndOfEpisodeSleepTimer.remainingPlaybackDuration(
                endPosition: episodeBoundaries.automaticEndPosition(duration: resolvedDuration()),
                position: snapshot.position,
                rate: snapshot.rate
            )
        }
    }

    public func setSleepTimer(duration: TimeInterval?) {
        setSleepTimer(mode: duration.map(PlaybackSleepTimerMode.duration) ?? .off)
    }

    public func setSleepTimer(mode: PlaybackSleepTimerMode) {
        setSleepTimer(mode: mode, now: .now)
    }

    func setSleepTimer(mode: PlaybackSleepTimerMode, now: Date) {
        clearExpiredSleepTimerRearm()
        sleepTimerTask?.cancel()

        switch mode {
        case .off:
            sleepTimerMode = .off
            snapshot.sleepTimerEndsAt = nil
            syncObservableState()
        case .duration(let duration):
            guard duration > 0 else {
                sleepTimerMode = .off
                snapshot.sleepTimerEndsAt = nil
                syncObservableState()
                return
            }
            sleepTimerMode = .duration(duration)
            scheduleSleepTimer(after: duration, now: now)
        case .endOfEpisode:
            guard snapshot.currentEpisode != nil else {
                sleepTimerMode = .off
                snapshot.sleepTimerEndsAt = nil
                syncObservableState()
                return
            }
            sleepTimerMode = .endOfEpisode
            snapshot.sleepTimerEndsAt = nil
            syncObservableState()
        }
    }

    public func extendSleepTimer(by interval: TimeInterval) {
        extendSleepTimer(by: interval, now: .now)
    }

    func extendSleepTimer(by interval: TimeInterval, now: Date) {
        guard case .duration = sleepTimerMode,
              let endsAt = snapshot.sleepTimerEndsAt
        else {
            return
        }

        let remaining = max(0, endsAt.timeIntervalSince(now))
        setSleepTimer(mode: .duration(remaining + interval), now: now)
    }

    private func scheduleSleepTimer(after duration: TimeInterval, now: Date) {
        let endsAt = now.addingTimeInterval(duration)
        snapshot.sleepTimerEndsAt = endsAt
        syncObservableState()
        sleepTimerTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(duration))
            } catch {
                return
            }

            guard let self else {
                return
            }

            self.pause(reason: "sleep timer")
            self.clearSleepTimer()
            self.rememberExpiredSleepTimer(mode: .duration(duration), now: .now)
        }
    }

    private func installPeriodicTimeObserver(
        for playerItem: AVPlayerItem,
        generation: Int
    ) {
        timeObserver = PlayerTimeObserver(token: player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            let observedPosition = time.seconds
            let observedDuration = playerItem.duration.seconds
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                guard isCurrentItemCallback(playerItem, generation: generation) else {
                    return
                }

                handleObservedPlaybackPosition(
                    observedPosition,
                    duration: observedDuration,
                    observationGeneration: generation
                )
            }
        })
    }

    func handleObservedPlaybackPosition(
        _ observedPosition: TimeInterval,
        duration observedDuration: TimeInterval?
    ) {
        handleObservedPlaybackPosition(
            observedPosition,
            duration: observedDuration,
            observationGeneration: currentItemObservationGeneration
        )
    }

    func handleObservedPlaybackPosition(
        _ observedPosition: TimeInterval,
        duration observedDuration: TimeInterval?,
        observationGeneration: Int
    ) {
        guard observationGeneration == currentItemObservationGeneration,
              snapshot.currentEpisode != nil
        else {
            return
        }
        guard !hasFinishedCurrentEpisode else {
            return
        }

        let previousPosition = snapshot.position
        let durationChanged = updateDuration(from: observedDuration)
        let newPosition = clampPlaybackPosition(observedPosition, to: resolvedDuration())
        guard shouldAcceptObservedPosition(newPosition) else {
            if durationChanged {
                publishPlaybackState()
            }
            return
        }

        let positionChanged = snapshot.position != newPosition
        if positionChanged {
            snapshot.position = newPosition
        }

        if completeAtOutroIfNeeded(
            previousPosition: previousPosition,
            position: newPosition
        ) {
            return
        }

        if evaluateAutoSkip(
            previousPosition: previousPosition,
            position: newPosition,
            cause: .acceptedTick
        ) {
            return
        }

        guard durationChanged || positionChanged else {
            return
        }

        if durationChanged {
            publishPlaybackState()
        } else {
            syncObservableState()
            if progressiveDownload?.isStreaming == true, publishedPosition?.duration != presentationDuration {
                publishPlaybackState()
            }
        }
    }

    /// Each call installs its own periodic observer, removed when the consuming task ends.
    /// Samples read the player directly and never touch `snapshot`.
    public func mediaClockSamples(
        interval: TimeInterval = 1.0 / 30.0
    ) -> AsyncStream<PlaybackMediaClockSample> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: PlaybackMediaClockSample.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        mediaClockContinuations[id] = continuation
        mediaClockIntervals[id] = interval
        installMediaClockObserver(id, interval: interval, continuation: continuation)
        if pauseShorteningEngine?.isAudible == true {
            startMediaClockTimer(id, interval: interval)
        }
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.removeMediaClockClient(id)
            }
        }
        // Primed so a consumer subscribing while paused renders without waiting for playback.
        if let sample = currentMediaClockSample() {
            continuation.yield(sample)
        }
        return stream
    }

    var mediaClockClientCount: Int {
        mediaClockObservers.count
    }

    public var currentItemSourceIdentity: PlaybackItemSourceIdentity? {
        if let pauseShorteningEngine {
            let url = pauseShorteningEngine.asset.url
            return PlaybackItemSourceIdentity(
                assetURL: url,
                kind: url.isFileURL ? .localFile : .networkStream,
                itemDuration: pauseShorteningEngine.duration
            )
        }
        guard let item = player.currentItem, let asset = item.asset as? AVURLAsset else {
            return nil
        }

        let kind: PlaybackItemSourceIdentity.Kind = if asset.url.isFileURL {
            .localFile
        } else {
            .networkStream
        }
        let itemDuration = item.duration.seconds
        return PlaybackItemSourceIdentity(
            assetURL: asset.url,
            kind: kind,
            itemDuration: itemDuration.isFinite && itemDuration > 0 ? itemDuration : nil
        )
    }

    /// `position`, brought up to what has been heard since the last tick when pauses are shortened.
    public var positionToSave: TimeInterval {
        position(caughtUpWith: pauseShorteningEngine?.currentTime) ?? position
    }

    private func currentMediaClockSample() -> PlaybackMediaClockSample? {
        if let pauseShorteningEngine {
            let isAudible = pauseShorteningEngine.isAudible
            return PlaybackMediaClockSample(
                position: pauseShorteningEngine.currentTime,
                rate: isAudible ? snapshot.rate : 0,
                isPlaying: isAudible
            )
        }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite else {
            return nil
        }
        return PlaybackMediaClockSample(
            position: seconds,
            rate: player.rate,
            isPlaying: player.timeControlStatus == .playing
        )
    }

    private func installMediaClockObserver(
        _ id: UUID,
        interval: TimeInterval,
        continuation: AsyncStream<PlaybackMediaClockSample>.Continuation
    ) {
        mediaClockObservers[id] = PlayerTimeObserver(token: player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: interval, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            // AVPlayer invokes this callback on the explicitly supplied main
            // queue, so avoid allocating a MainActor hop at display cadence.
            MainActor.assumeIsolated {
                guard let self, let sample = self.currentMediaClockSample() else {
                    return
                }
                continuation.yield(sample)
            }
        })
    }

    private func removeMediaClockClient(_ id: UUID) {
        if let observer = mediaClockObservers.removeValue(forKey: id) {
            player.removeTimeObserver(observer.token)
        }
        mediaClockTimers.removeValue(forKey: id)?.cancel()
        mediaClockIntervals[id] = nil
        mediaClockContinuations.removeValue(forKey: id)?.finish()
    }

    private func configurePlayer() {
        // Audio-only app: external playback hands the stream to a video-capable
        // AirPlay receiver (Mac, Apple TV), which opens a video surface and
        // bypasses the Voice Boost tap. Keep AirPlay on the audio route instead.
        player.allowsExternalPlayback = false
        observePlayerTimeControlStatus()
    }

    /// Every observer token belongs to the player that issued it, so each comes off the old
    /// player before the swap and goes onto the new one after it.
    private func installNewPlayer() {
        forgetLostAudioSession()
        removeCurrentItemObservations()
        retirePauseShorteningEngine()
        for observer in mediaClockObservers.values {
            player.removeTimeObserver(observer.token)
        }
        mediaClockObservers.removeAll()
        playerTimeControlStatusObservation?.invalidate()
        player.pause()
        player.replaceCurrentItem(with: nil)

        player = AVPlayer()
        isPlayerOrphaned = false
        configurePlayer()
        for (id, interval) in mediaClockIntervals {
            guard let continuation = mediaClockContinuations[id] else {
                continue
            }
            installMediaClockObserver(id, interval: interval, continuation: continuation)
        }
        recordDiagnosticsEvent("replaced player")
    }

    private func replacePlayerKeepingCurrentEpisode() {
        catchUpPosition(with: pauseShorteningEngine?.currentTime)
        installNewPlayer()
        guard snapshot.currentEpisode != nil, rebuildCurrentItem() else {
            return
        }
        if !isPlaybackRequested {
            snapshot.state = .paused
            publishPlaybackState()
        }
    }

    private func observePlayerTimeControlStatus() {
        playerTimeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handlePlayerTimeControlStatusChanged()
            }
        }
    }

    private func installRemoteCommands() {
        mediaSession.install(RemoteCommandHandlers(
            play: { [weak self] in
                self?.play(source: "remote play command")
            },
            pause: { [weak self] in
                self?.pause(reason: "remote pause command")
            },
            togglePlayPause: { [weak self] in
                self?.togglePlayPause(source: "remote toggle command")
            },
            skipForward: { [weak self] in
                self?.skipForward()
            },
            skipBackward: { [weak self] in
                self?.skipBackward()
            },
            nextTrack: { [weak self] in
                self?.handleNextTrackCommand()
            },
            seek: { [weak self] position in
                self?.seek(to: position, intent: .scrub)
            },
            changeRate: { [weak self] rate in
                self?.handleRemotePlaybackRateChange(rate)
            }
        ))
    }

    private func skipForward() {
        skip(by: skipForwardInterval)
    }

    private func skipBackward() {
        skip(by: -skipBackwardInterval)
    }

    func handleNextTrackCommand() {
        if hasQueuedNextEpisode, let nextTrackHandler {
            nextTrackHandler()
        } else {
            skipForward()
        }
    }

    func handleRemotePlaybackRateChange(_ rate: Float) {
        if let remotePlaybackRateChangeHandler {
            remotePlaybackRateChangeHandler(rate)
        } else {
            setRate(rate)
        }
    }

    private func installAudioSessionObservers() {
        #if os(iOS) || os(tvOS) || os(visionOS)
        audioSessionInterruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleAudioSessionInterruption(rawType: rawType, rawOptions: rawOptions)
            }
        }

        audioSessionRouteChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
                as? AVAudioSessionRouteDescription
            let previousOutputs = previousRoute?.outputs.map(\.portType.rawValue) ?? []
            Task { @MainActor [weak self] in
                let currentOutputs = await Self.currentAudioRouteOutputs()
                self?.handleAudioSessionRouteChange(
                    rawReason: rawReason,
                    previousOutputs: previousOutputs,
                    currentOutputs: currentOutputs
                )
            }
        }

        audioSessionMediaServicesResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAudioSessionMediaServicesWereReset()
            }
        }
        #endif
    }

    private func removeAudioSessionObservers() {
        if let audioSessionInterruptionObserver {
            NotificationCenter.default.removeObserver(audioSessionInterruptionObserver)
            self.audioSessionInterruptionObserver = nil
        }
        if let audioSessionRouteChangeObserver {
            NotificationCenter.default.removeObserver(audioSessionRouteChangeObserver)
            self.audioSessionRouteChangeObserver = nil
        }
        if let audioSessionMediaServicesResetObserver {
            NotificationCenter.default.removeObserver(audioSessionMediaServicesResetObserver)
            self.audioSessionMediaServicesResetObserver = nil
        }
    }

    private func handleAudioSessionInterruption(rawType: UInt?, rawOptions: UInt?) {
        #if os(iOS) || os(tvOS) || os(visionOS)
        guard let rawType,
              let type = AVAudioSession.InterruptionType(rawValue: rawType)
        else {
            return
        }

        switch type {
        case .began:
            handleAudioSessionInterruptionBegan()
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions ?? 0)
            handleAudioSessionInterruptionEnded(shouldResume: options.contains(.shouldResume))
        @unknown default:
            break
        }
        #endif
    }

    func handleAudioSessionMediaServicesWereReset() {
        recordDiagnosticsEvent("audio session media services reset")
        replacePlayerKeepingCurrentEpisode()

        guard isPlaybackRequested, snapshot.currentEpisode != nil else {
            return
        }

        play(source: "audio session media services reset")
    }

    func handleAudioSessionInterruptionBegan() {
        let recordedResumeIntent = PlaybackInterruptionResumePolicy.shouldRecordResumeIntent(
            isPlaybackRequested: isPlaybackRequested,
            state: snapshot.state
        )
        // The engine and the system can report one interruption on opposite sides of a player switch.
        let priorResumeIntent = shouldResumeAfterInterruption
        forgetLostAudioSession()
        guard snapshot.currentEpisode != nil else {
            isPlaybackRequested = false
            player.pause()
            shouldResumeAfterInterruption = false
            return
        }
        pause(reason: "audio session interruption began")
        shouldResumeAfterInterruption = recordedResumeIntent || priorResumeIntent
    }

    private func forgetLostAudioSession() {
        invalidateAudioSessionActivation()
        isAudioSessionActive = false
        dropAutoSkipCue()
        invalidatePreviewCue(sessionLost: true)
    }

    func handleAudioSessionInterruptionEnded(shouldResume: Bool) {
        defer {
            shouldResumeAfterInterruption = false
        }

        guard PlaybackInterruptionResumePolicy.shouldResume(
            operatingSystemShouldResume: shouldResume,
            recordedResumeIntent: shouldResumeAfterInterruption,
            hasCurrentEpisode: snapshot.currentEpisode != nil
        ) else {
            return
        }

        play(source: "audio session interruption ended")
    }

    #if os(iOS) || os(tvOS) || os(visionOS)
    /// Port types only (`AirPlay`, `BluetoothA2DP`, `Speaker`): port names are
    /// the user's device names and the event log persists on disk.
    @concurrent
    private static func currentAudioRouteOutputs() async -> [String] {
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
    }
    #endif

    private func handleAudioSessionRouteChange(
        rawReason: UInt?,
        previousOutputs: [String],
        currentOutputs: [String]
    ) {
        #if os(iOS) || os(tvOS) || os(visionOS)
        guard let rawReason,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason)
        else {
            return
        }

        recordDiagnosticsEvent(
            "audio route changed reason=\(AVFoundationPlaybackDiagnosticsFormatter.routeChangeReason(reason)) from=\(previousOutputs.joined(separator: ",")) to=\(currentOutputs.joined(separator: ",")) externalPlayback=\(player.isExternalPlaybackActive)"
        )

        switch reason {
        case .oldDeviceUnavailable:
            handleAudioSessionOldDeviceUnavailable()
        default:
            break
        }
        #endif
    }

    func handleAudioSessionOldDeviceUnavailable() {
        silenceAutoSkipCue()
        invalidatePreviewCue()
        guard snapshot.currentEpisode != nil else {
            return
        }

        if case .failed = snapshot.state {
            shouldResumeAfterInterruption = false
            recordDiagnosticsEvent("old audio route unavailable while playback failed")
            return
        }

        pause(reason: "old audio route unavailable")
    }

    private func makeDirectPlayerItem(
        audioURL: URL,
        continuationState: VoiceBoostContinuationState? = nil
    ) -> AVPlayerItem {
        currentItemLocalFileIdentity = PlaybackLocalFileIdentity(at: audioURL)
        // Local files get precise timing: karaoke equates item media time with transcript
        // timestamps, and the default estimated MP3 timing misreports duration and lands
        // seeks at the wrong bytes in stitched or VBR files.
        let options: [String: Any]? = audioURL.isFileURL
            ? [AVURLAssetPreferPreciseDurationAndTimingKey: true]
            : nil
        let asset = AVURLAsset(url: audioURL, options: options)
        let playerItem = AVPlayerItem(asset: asset)
        if audioURL == mp3StreamURL, isPauseShorteningEnabled {
            playerItem.preferredForwardBufferDuration = 8
        }
        installVoiceBoostTap(on: playerItem, continuationState: continuationState)
        scheduleTrackBoundVoiceBoostTapInstall(for: playerItem, asset: asset)
        return playerItem
    }

    private func scheduleTrackBoundVoiceBoostTapInstall(for playerItem: AVPlayerItem, asset: AVURLAsset) {
        voiceBoostTrackLoadTask?.cancel()
        guard voiceBoostConfiguration.isEnabled else {
            voiceBoostTrackLoadTask = nil
            return
        }

        voiceBoostTrackLoadTask = Task { @MainActor [weak self, weak playerItem] in
            do {
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                // Track loading can resume after item/configuration changes; keep these guards beside the install.
                guard !Task.isCancelled,
                      let self,
                      let playerItem,
                      self.player.currentItem === playerItem,
                      voiceBoostConfiguration.isEnabled,
                      let audioTrack = audioTracks.first
                else {
                    return
                }

                installVoiceBoostTap(on: playerItem, audioTrack: audioTrack)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else {
                    return
                }
                self?.voiceBoostTapDiagnostics?.recordTapInstallFailure(error)
            }
        }
    }

    private func installVoiceBoostTap(
        on playerItem: AVPlayerItem,
        audioTrack: AVAssetTrack? = nil,
        continuationState: VoiceBoostContinuationState? = nil
    ) {
        // A fresh load passes neither state nor track. A same-session rebuild
        // and its later track binding must both retain the measurement history.
        let carriedState = continuationState ?? (audioTrack != nil
            ? currentVoiceBoostTap?.captureContinuationState() : nil)
        currentVoiceBoostTap = nil
        pendingVoiceBoostContinuationState = nil
        guard voiceBoostConfiguration.isEnabled else {
            // Retain adaptation without installing a disabled tap: a local
            // handoff must not introduce audio callbacks while Voice Boost is off.
            pendingVoiceBoostContinuationState = carriedState
            playerItem.audioMix = nil
            return
        }

        do {
            voiceBoostTapDiagnostics?.recordTapInstallAttempt()
            let tap = try voiceBoostAudioTapFactory(voiceBoostConfiguration, voiceBoostTapDiagnostics)
            voiceBoostTapDiagnostics?.recordTapInstallSuccess()
            if let carriedState {
                tap.seedContinuationState(carriedState)
            }
            let inputParameters = if let audioTrack {
                AVMutableAudioMixInputParameters(track: audioTrack)
            } else {
                AVMutableAudioMixInputParameters()
            }
            inputParameters.audioTapProcessor = tap.audioTapProcessor

            let audioMix = AVMutableAudioMix()
            audioMix.inputParameters = [inputParameters]
            playerItem.audioMix = audioMix
            currentVoiceBoostTap = tap
            recordDiagnosticsEvent(
                "voice boost installed history=\(carriedState?.integratedBlockCount ?? 0) gain=\(carriedState?.controlSnapshot.currentAutoGainDB ?? 0) trackBound=\(audioTrack != nil) enabled=\(voiceBoostConfiguration.isEnabled)"
            )
        } catch {
            if case VoiceBoostAudioTapError.creationFailed(let status) = error {
                voiceBoostTapDiagnostics?.recordTapCreationFailure(status: status)
            } else {
                voiceBoostTapDiagnostics?.recordTapCreationFailure(status: nil)
            }
            playerItem.audioMix = nil
            currentVoiceBoostTap = nil
        }
    }

    private func observeCurrentItem(_ playerItem: AVPlayerItem) {
        currentItemGeneration += 1
        let generation = currentItemObservationGeneration
        installPeriodicTimeObserver(for: playerItem, generation: generation)
        observeEnd(of: playerItem, generation: generation)
        observePlaybackStall(of: playerItem, generation: generation)
        observeDuration(of: playerItem, generation: generation)
        observeStatus(of: playerItem, generation: generation)
        observeBuffering(of: playerItem, generation: generation)
        refreshSkipZoneBoundaryObservers()
    }

    private func observeEnd(of playerItem: AVPlayerItem, generation: Int) {
        currentItemEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      isCurrentItemCallback(playerItem, generation: generation)
                else {
                    return
                }
                handleCurrentItemDidPlayToEnd(playerItem)
            }
        }
    }

    private func observePlaybackStall(of playerItem: AVPlayerItem, generation: Int) {
        currentItemPlaybackStalledObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      isCurrentItemCallback(playerItem, generation: generation)
                else {
                    return
                }
                handleCurrentItemPlaybackStalled(playerItem)
            }
        }
    }

    private func observeDuration(of playerItem: AVPlayerItem, generation: Int) {
        currentItemDurationObservation = playerItem.observe(\.duration, options: [.initial, .new]) { [weak self] item, _ in
            let observedDuration = item.duration.seconds
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                guard isCurrentItemCallback(item, generation: generation) else {
                    return
                }
                handleObservedDuration(
                    observedDuration,
                    observationGeneration: generation
                )
            }
        }
    }

    private func observeStatus(of playerItem: AVPlayerItem, generation: Int) {
        currentItemStatusObservation = playerItem.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      isCurrentItemCallback(item, generation: generation)
                else {
                    return
                }
                handleCurrentItemStatusChanged(item)
            }
        }
    }

    private func observeBuffering(of playerItem: AVPlayerItem, generation: Int) {
        currentItemLikelyToKeepUpObservation = playerItem.observe(
            \.isPlaybackLikelyToKeepUp,
            options: [.new]
        ) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      isCurrentItemCallback(item, generation: generation)
                else {
                    return
                }
                handleCurrentItemBufferingChanged(item)
            }
        }

        currentItemBufferEmptyObservation = playerItem.observe(
            \.isPlaybackBufferEmpty,
            options: [.new]
        ) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      isCurrentItemCallback(item, generation: generation)
                else {
                    return
                }
                handleCurrentItemBufferingChanged(item)
            }
        }
    }

    private func removeCurrentItemObservations() {
        currentItemObservationGeneration += 1
        // Completions of seeks issued before the bump are dropped, so they are no longer counted.
        seeksInFlight = 0
        if let timeObserver {
            player.removeTimeObserver(timeObserver.token)
            self.timeObserver = nil
        }
        removeOutroBoundaryObserver()
        removeSkipZoneBoundaryObservers()
        if let currentItemEndObserver {
            NotificationCenter.default.removeObserver(currentItemEndObserver)
            self.currentItemEndObserver = nil
        }
        if let currentItemPlaybackStalledObserver {
            NotificationCenter.default.removeObserver(currentItemPlaybackStalledObserver)
            self.currentItemPlaybackStalledObserver = nil
        }
        currentItemDurationObservation?.invalidate()
        currentItemDurationObservation = nil
        currentItemStatusObservation?.invalidate()
        currentItemStatusObservation = nil
        currentItemLikelyToKeepUpObservation?.invalidate()
        currentItemLikelyToKeepUpObservation = nil
        currentItemBufferEmptyObservation?.invalidate()
        currentItemBufferEmptyObservation = nil
    }

    private func handlePlayerTimeControlStatusChanged() {
        guard snapshot.currentEpisode != nil, isPlaybackRequested, isAudioSessionActive else {
            return
        }

        switch player.timeControlStatus {
        case .playing:
            snapshot.state = .playing
            publishPlaybackState()
        case .waitingToPlayAtSpecifiedRate:
            transitionToBuffering(reason: "player waiting reason=\(player.reasonForWaitingToPlay?.rawValue ?? "nil")")
        case .paused:
            break
        @unknown default:
            break
        }
    }

    private func handleCurrentItemStatusChanged(_ playerItem: AVPlayerItem) {
        guard player.currentItem === playerItem else {
            return
        }

        switch playerItem.status {
        case .unknown:
            if isPlaybackRequested, isAudioSessionActive {
                transitionToBuffering(reason: "item status unknown")
            }
        case .readyToPlay:
            if updateDuration(from: playerItem.duration) {
                publishPlaybackState()
            }
            if isPlaybackRequested {
                if isAudioSessionActive {
                    requestPlaybackForReadyItem(playerItem)
                }
            } else if snapshot.state == .loading || snapshot.state == .buffering {
                snapshot.state = .paused
                publishPlaybackState()
            }
        case .failed:
            handleFailedCurrentItem(playerItem)
        @unknown default:
            failPlayback(message: "This episode could not be played.")
        }
    }

    private func handleCurrentItemBufferingChanged(_ playerItem: AVPlayerItem) {
        guard player.currentItem === playerItem,
              playerItem.status == .readyToPlay,
              isPlaybackRequested,
              isAudioSessionActive
        else {
            return
        }

        if playerItem.isPlaybackBufferEmpty {
            transitionToBuffering(reason: "item playback buffer empty")
        } else if playerItem.isPlaybackLikelyToKeepUp {
            requestPlaybackForReadyItem(playerItem)
        }
    }

    private func handleCurrentItemPlaybackStalled(_ playerItem: AVPlayerItem) {
        guard player.currentItem === playerItem, snapshot.currentEpisode != nil else {
            return
        }

        handleCurrentItemPlaybackStalled()
    }

    func handleCurrentItemPlaybackStalled() {
        if isPlaybackRequested {
            recordDiagnosticsEvent("playback stalled at \(diagnosticsTime(snapshot.position))")
            transitionToBuffering(reason: "AVPlayerItemPlaybackStalled")
            resumeUsingAutomaticBufferWaiting()
        }
    }

    var automaticallyWaitsToMinimizeStalling: Bool {
        player.automaticallyWaitsToMinimizeStalling
    }

    private func requestPlaybackForCurrentItem() {
        if let pauseShorteningEngine {
            if let source = progressiveDownload, source.isStreaming {
                source.setStreamingPaused(false)
                if pauseShorteningEngine.needsStartupMonitoring, progressiveStartup == nil {
                    monitorStartup(source, engine: pauseShorteningEngine)
                }
            }
            pauseShorteningEngine.play(rate: snapshot.rate)
            snapshot.state = pauseShorteningEngine.isAudible ? .playing : .buffering
            recordDiagnosticsEvent(
                "requested pause shortening playback result=\(snapshot.state.accessibilityDescription)"
            )
            publishPlaybackState()
            return
        }
        guard let playerItem = player.currentItem else {
            failPlayback(message: "This episode could not be played.")
            return
        }

        switch playerItem.status {
        case .readyToPlay:
            requestPlaybackForReadyItem(playerItem)
        case .failed:
            handleFailedCurrentItem(playerItem)
        case .unknown:
            transitionToBuffering(reason: "request playback for unknown item")
            player.rate = snapshot.rate
        @unknown default:
            failPlayback(message: "This episode could not be played.")
        }
    }

    private func requestPlaybackForReadyItem(_ playerItem: AVPlayerItem) {
        guard player.currentItem === playerItem, snapshot.currentEpisode != nil else {
            return
        }

        // This path follows an explicit user request, so immediate start is
        // preferable to AVPlayer extending the tap-to-audio delay.
        playbackStartBehaviorObserver?(.immediateUserRequest)
        player.playImmediately(atRate: snapshot.rate)
        switch player.timeControlStatus {
        case .playing:
            snapshot.state = .playing
        case .waitingToPlayAtSpecifiedRate, .paused:
            snapshot.state = .buffering
        @unknown default:
            snapshot.state = .buffering
        }
        recordDiagnosticsEvent(
            "requested ready item playback result=\(snapshot.state.accessibilityDescription) timeControlStatus=\(diagnosticsTimeControlStatus) waitingReason=\(player.reasonForWaitingToPlay?.rawValue ?? "nil")"
        )
        publishPlaybackState()
    }

    private func resumeUsingAutomaticBufferWaiting() {
        playbackStartBehaviorObserver?(.automaticBufferWaiting)
        player.defaultRate = snapshot.rate
        player.play()
    }

    private var needsCurrentItemRebuildForPlaybackRetry: Bool {
        guard snapshot.currentEpisode != nil else {
            return false
        }
        if needsNewPlayer {
            return true
        }
        if case .failed = snapshot.state {
            return true
        }
        if pauseShorteningEngine != nil {
            return false
        }
        guard let currentItem = player.currentItem else {
            return true
        }

        return currentItem.status == .failed
    }

    private func rebuildCurrentItem(preservingChapters: Bool = false) -> Bool {
        guard let episode = snapshot.currentEpisode,
              let audioURL = episode.audioURL
        else {
            failPlayback(message: "This episode could not be played.")
            return false
        }

        // A deliberate landing inside an ad should survive the player change until it actually lands.
        let continueSeek = seeksInFlight > 0 && (latestSeekIntent == .chapter || latestSeekIntent == .scrub)
        if needsNewPlayer {
            installNewPlayer()
        }
        if pauseShorteningEngine != nil || shortensPauses(in: audioURL) {
            let generation = currentItemObservationGeneration
            catchUpPosition(with: playerTime)
            // That can finish the episode, and the finish can replace or unload it.
            guard generation == currentItemObservationGeneration else {
                return false
            }
        }
        removeCurrentItemObservations()
        retirePauseShorteningEngine()
        playbackPositionProtection.clear()
        voiceBoostTrackLoadTask?.cancel()
        voiceBoostTrackLoadTask = nil
        player.pause()
        let continuationState = currentVoiceBoostTap?.captureContinuationState()
            ?? pendingVoiceBoostContinuationState
        currentVoiceBoostTap = nil

        installCurrentItem(audioURL: audioURL, continuationState: continuationState, preservingChapters: preservingChapters)

        if continueSeek || snapshot.position > 0 {
            seekPlayer(to: snapshot.position, mode: continueSeek ? .userInitiated(latestSeekIntent) : .restoredPosition)
        }

        snapshot.state = .loading
        recordDiagnosticsEvent("rebuilt player item at \(diagnosticsTime(snapshot.position))")
        publishPlaybackState()
        return true
    }

    private func installCurrentItem(
        audioURL: URL,
        continuationState: VoiceBoostContinuationState? = nil,
        preservingChapters: Bool = false
    ) {
        if #available(macOS 27, iOS 27, *), shortensPauses(in: audioURL) {
            installPauseShorteningEngine(audioURL: audioURL, continuationState: continuationState)
        } else {
            let playerItem = makeDirectPlayerItem(audioURL: audioURL, continuationState: continuationState)
            player.replaceCurrentItem(with: playerItem)
            observeCurrentItem(playerItem)
        }
        refreshChapterSource(preservingChapters: preservingChapters)
        refreshOutroBoundaryObserver()
    }

    private func continueAfterRebuild() {
        guard isPlaybackRequested else {
            snapshot.state = .paused
            publishPlaybackState()
            return
        }

        if isAudioSessionActive {
            requestPlaybackForCurrentItem()
        } else {
            beginAudioSessionActivation()
        }
    }

    // MARK: - Pause shortening

    private func shortensPauses(in audioURL: URL) -> Bool {
        guard #available(macOS 27, iOS 27, *) else {
            return false
        }
        return isPauseShorteningEnabled && !hasPauseShorteningFailed
            && (audioURL.isFileURL || progressiveDownload?.sourceURL == audioURL || audioURL == mp3StreamURL)
    }

    @available(macOS 27, iOS 27, *)
    private func installPauseShorteningEngine(
        audioURL: URL,
        continuationState: VoiceBoostContinuationState?
    ) {
        currentItemLocalFileIdentity = PlaybackLocalFileIdentity(at: audioURL)
        currentVoiceBoostTap = nil
        pendingVoiceBoostContinuationState = nil
        // Left at its rate, a player with no item reports that it is waiting to play.
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentItemGeneration += 1
        let generation = currentItemObservationGeneration
        if audioURL == mp3StreamURL {
            if progressiveDownload?.isStreaming != true || progressiveDownload?.sourceURL != audioURL
                || progressiveDownload?.isInvalidated == true {
                progressiveDownload?.invalidate()
                progressiveDownload = .streaming(sourceURL: audioURL)
            }
            progressiveDownload?.setStreamingPaused(true)
            progressiveDownload?.onChapters = { [weak self] chapters in
                guard let self, currentItemObservationGeneration == generation, embeddedChapters != chapters else { return }
                embeddedChapters = chapters
                chapterRevision += 1
            }
            startedWithProgressiveDownload = true
            snapshot.duration = nil
            snapshot.currentEpisode?.duration = nil
        }
        let engine = PauseShorteningEngine(
            fileURL: audioURL,
            startPosition: snapshot.position,
            voiceBoostConfiguration: voiceBoostConfiguration,
            voiceBoostContinuationState: continuationState,
            voiceBoostDiagnostics: voiceBoostTapDiagnostics,
            progressiveDownload: progressiveDownload
        ) { [weak self] event in
            self?.handlePauseShorteningEvent(event, generation: generation)
        }
        pauseShorteningEngine = engine
        if let progressiveDownload, !progressiveDownload.isStreaming {
            monitorStartup(progressiveDownload, engine: engine)
        }
    }

    private func monitorStartup(_ progressiveDownload: ProgressiveMP3Download, engine: any PauseShorteningPlaying) {
        let generation = currentItemObservationGeneration
        progressiveStartup = Task { [weak self, weak engine] in
            // The head, trailer and target can require separate round trips.
            var previous = 0
            var lastAdvance = 0
            let lastAttempt = progressiveDownload.isStreaming ? 10 : 4
            for attempt in 0 ... lastAttempt {
                try? await Task.sleep(for: .seconds(attempt == 0 ? 2 : 1))
                guard !Task.isCancelled, let self, self.progressiveDownload === progressiveDownload,
                      engine?.needsStartupMonitoring == true, progressiveDownload.completedIdentity == nil else {
                    return
                }
                let bytes = progressiveDownload.readableByteCount
                let live = !progressiveDownload.isInvalidated
                if bytes > previous { lastAdvance = attempt }
                let awaitingBody = bytes == 0 && attempt < 2
                    && (progressiveDownload.isStreaming || progressiveDownload.onStartupTimeout != nil)
                let seeking = progressiveDownload.isStreaming && bytes > 0 && attempt - lastAdvance < 3
                guard live, attempt < lastAttempt, bytes > previous || awaitingBody || seeking else {
                    handlePauseShorteningEvent(.failed(URLError(.timedOut)), generation: generation)
                    return
                }
                previous = bytes
            }
        }
    }

    /// Always after `removeCurrentItemObservations()`:
    ///   that starts a new generation
    ///   a pending seek fails inside this call, and is ignored as the old generation's
    private func retirePauseShorteningEngine() {
        progressiveStartup?.cancel()
        progressiveStartup = nil
        promotedDurationTask?.cancel()
        promotedDurationTask = nil
        progressiveDownload?.onStartupTimeout = nil
        progressiveDownload?.onChapters = nil
        progressiveDownload?.invalidate()
        progressiveDownload = nil
        guard let engine = pauseShorteningEngine else {
            return
        }

        pauseShorteningEngine = nil
        stopMediaClockTimers()
        pendingVoiceBoostContinuationState = engine.captureVoiceBoostContinuationState()
        engine.invalidate()
    }

    private func handlePauseShorteningEvent(_ event: PauseShorteningEvent, generation: Int) {
        guard generation == currentItemObservationGeneration,
              snapshot.currentEpisode != nil,
              let engine = pauseShorteningEngine
        else {
            return
        }

        switch event {
        case .ready(let duration):
            handleObservedDuration(duration, observationGeneration: generation)
            if isPlaybackRequested, isAudioSessionActive {
                requestPlaybackForCurrentItem()
            }
        case .tick(let episodeTime):
            handleObservedPlaybackPosition(
                episodeTime,
                duration: engine.duration,
                observationGeneration: generation
            )
            // The item can be another one by now:
            //   the position reaches the outro and finishes the episode
            //   the finish loads the next one
            if generation == currentItemObservationGeneration {
                republishPositionIfDrifted()
            }
        case .boundary(let time, let lateness):
            handlePauseShorteningBoundary(time, lateness: lateness, observationGeneration: generation)
        case .audibleChanged(let isAudible):
            handlePauseShorteningAudibleChanged(isAudible, engine: engine)
        case .ended:
            handleCurrentItemDidPlayToEnd()
        case .failed(let error):
            recordDiagnosticsEvent(
                "pause shortening failed error=\(AVFoundationPlaybackDiagnosticsFormatter.errorSummary(for: error))"
            )
            if let source = progressiveDownload, source.completedIdentity == nil, progressiveStartup != nil || source.isStreaming {
                if (error as? URLError)?.code == .timedOut, !source.isInvalidated, let cancel = source.onStartupTimeout {
                    source.onStartupTimeout = nil
                    didTimeOutProgressiveStartup = true
                    cancel(source)
                    guard generation == currentItemObservationGeneration else { return }
                }
                if isPlaybackRequested {
                    beginFallbackTask()
                }
            }
            // An unindexed seek can still use the local asset reader after promotion.
            hasPauseShorteningFailed = progressiveDownload == nil || snapshot.currentEpisode?.audioURL?.isFileURL != true
            if rebuildCurrentItem(preservingChapters: progressiveDownload?.isStreaming == true) {
                continueAfterRebuild()
            }
        }
    }

    // Tearing down the engine ends its background time. AVPlayer still needs to
    // fetch the item before audio can keep the app running again.
    private func beginFallbackTask() {
        #if os(iOS)
        guard fallbackTask == .invalid else { return }
        fallbackTask = UIApplication.shared.beginBackgroundTask(withName: "Start streaming playback") { [weak self] in
            self?.endFallbackTask()
            self?.recordDiagnosticsEvent("stream fallback background time expired")
        }
        recordDiagnosticsEvent(fallbackTask == .invalid
            ? "stream fallback background time denied" : "stream fallback background time granted")
        #endif
    }

    private func endFallbackTask() {
        #if os(iOS)
        guard fallbackTask != .invalid else { return }
        let task = fallbackTask
        fallbackTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
        #endif
    }

    private func handlePauseShorteningAudibleChanged(_ isAudible: Bool, engine: any PauseShorteningPlaying) {
        if isAudible {
            progressiveDownload?.onStartupTimeout = nil
            progressiveStartup?.cancel()
            progressiveStartup = nil
            startMediaClockTimers()
            if isPlaybackRequested, isAudioSessionActive {
                snapshot.state = .playing
                publishPlaybackState()
            }
            return
        }

        stopMediaClockTimers()
        if let sample = currentMediaClockSample() {
            for continuation in mediaClockContinuations.values {
                continuation.yield(sample)
            }
        }
        guard isPlaybackRequested, !engine.hasReachedEnd else {
            return
        }
        if engine.resumesByItself {
            transitionToBuffering(reason: "pause shortening waits for audio")
        } else {
            recordDiagnosticsEvent("the system stopped pause shortening playback")
            handleAudioSessionInterruptionBegan()
        }
    }

    private func handlePauseShorteningBoundary(
        _ time: TimeInterval,
        lateness: TimeInterval,
        observationGeneration: Int
    ) {
        guard !hasFinishedCurrentEpisode else {
            return
        }
        // The position can be past the boundary already:
        //   the clock crosses it
        //   a pause catches the position up
        //   the crossing is reported
        let previousPosition = min(snapshot.position, time.nextDown)
        if time == outroBoundaryCutoff {
            handleOutroBoundaryReached(
                time,
                observationGeneration: observationGeneration,
                previousPosition: previousPosition
            )
        } else if let zone = playbackAdSkipPolicy.zones.first(where: { $0.startTime == time }) {
            // The engine's clock can jump most of a second past a start inside a removed pause.
            handleSkipZoneBoundaryReached(zone, playerTime: time + lateness, previousPosition: previousPosition)
        }
    }

    private func setBoundaries(of engine: any PauseShorteningPlaying) {
        outroBoundaryCutoff = episodeBoundaries.outroCutoff(duration: resolvedDuration())
        let zones = playbackAdSkipPolicy.isEnabled ? playbackAdSkipPolicy.zones : []
        let zoneStarts = zones
            .filter { $0.endTime - $0.startTime > Self.shortestObservedSkipZoneLength }
            .map(\.startTime)
        engine.setBoundaries(Set(zoneStarts + [outroBoundaryCutoff].compactMap(\.self)))
    }

    private var playerTime: TimeInterval {
        pauseShorteningEngine?.currentTime ?? player.currentTime().seconds
    }

    private func pausePlayer() {
        if let pauseShorteningEngine {
            if let source = progressiveDownload, source.isStreaming {
                progressiveStartup?.cancel()
                progressiveStartup = nil
                source.setStreamingPaused(true)
            }
            pauseShorteningEngine.pause()
        } else {
            player.pause()
        }
    }

    private func setPlayerRate(_ rate: Float) {
        if let pauseShorteningEngine {
            pauseShorteningEngine.setRate(rate)
        } else {
            player.rate = rate
        }
    }

    /// True when that finished the episode, which would otherwise play on past its outro cutoff:
    ///   the clock crosses the cutoff
    ///   the position is caught up, and a seek or a new item starts from there
    ///   the crossing is never reported, because it lies before that start
    @discardableResult
    private func catchUpPosition(with time: TimeInterval?) -> Bool {
        guard let position = position(caughtUpWith: time) else {
            return false
        }
        let previousPosition = snapshot.position
        snapshot.position = position
        return isPlaybackRequested
            && completeAtOutroIfNeeded(previousPosition: previousPosition, position: position)
    }

    /// Ticks are a second of heard audio apart, and a removed pause makes that more of the episode.
    /// Nil after a finish and during a seek, which have set the position themselves.
    private func position(caughtUpWith time: TimeInterval?) -> TimeInterval? {
        guard let time, !hasFinishedCurrentEpisode, !isSeekInFlight else {
            return nil
        }
        return max(snapshot.position, clampPlaybackPosition(time, to: resolvedDuration()))
    }

    /// The system runs the elapsed time on from the last publish at the chosen speed, and each
    /// removed pause leaves it further behind.
    private func republishPositionIfDrifted() {
        guard snapshot.state == .playing, let publishedPosition else {
            return
        }
        let elapsed = publishedPosition.at.duration(to: .now) / .seconds(1)
        let shown = publishedPosition.position + elapsed * Double(snapshot.rate)
        if elapsed >= 1, abs(snapshot.position - shown) > 1 {
            publishPlaybackState()
        }
    }

    private func startMediaClockTimers() {
        for (id, interval) in mediaClockIntervals {
            startMediaClockTimer(id, interval: interval)
        }
    }

    private func startMediaClockTimer(_ id: UUID, interval: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let sample = self.currentMediaClockSample() else {
                    return
                }
                self.mediaClockContinuations[id]?.yield(sample)
            }
        }
        mediaClockTimers[id] = timer
        timer.activate()
    }

    private func stopMediaClockTimers() {
        for timer in mediaClockTimers.values {
            timer.cancel()
        }
        mediaClockTimers.removeAll()
    }

    private func handleFailedCurrentItem(_ playerItem: AVPlayerItem) {
        if PlaybackFailureRecoveryPolicy.isMediaServicesReset(playerItem.error) {
            // The orphaned player's clock keeps running: its observers come off before the
            // position can pass audio nobody heard.
            isPlayerOrphaned = true
            recordFailedItemDiagnostics(playerItem, error: playerItem.error, prefix: "media services reset")
            removeCurrentItemObservations()
            forgetLostAudioSession()
            pause(reason: "media services reset")
            return
        }
        if recoverFromFailedCurrentItemIfNeeded(playerItem) {
            return
        }
        failPlayback(error: playerItem.error, failedItem: playerItem)
    }

    private func transitionToBuffering(reason: String) {
        guard snapshot.currentEpisode != nil, snapshot.state != .buffering else {
            return
        }

        snapshot.state = .buffering
        recordDiagnosticsEvent("buffering reason=\(reason)")
        publishPlaybackState()
    }

    private func recoverFromFailedCurrentItemIfNeeded(_ playerItem: AVPlayerItem) -> Bool {
        guard player.currentItem === playerItem,
              snapshot.currentEpisode != nil,
              isPlaybackRequested,
              playbackFailureRecoveryPolicy.shouldAttemptAutomaticRetry(
                error: playerItem.error,
                errorLog: playerItem.errorLog()
              )
        else {
            return false
        }

        recordFailedItemDiagnostics(playerItem, error: playerItem.error, prefix: "transient failure")
        recordDiagnosticsEvent(
            "automatic transient playback retry attempt=\(playbackFailureRecoveryPolicy.automaticTransientFailureRetryCount) at \(diagnosticsTime(snapshot.position))"
        )

        guard rebuildCurrentItem() else {
            return true
        }

        requestPlaybackForCurrentItem()
        return true
    }

    private func failPlayback(error: (any Error)?, failedItem: AVPlayerItem? = nil) {
        recordFailedItemDiagnostics(failedItem, error: error, prefix: "terminal failure")
        let message = error?.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if let message, !message.isEmpty {
            failPlayback(message: "This episode could not be played. \(message)")
        } else {
            failPlayback(message: "This episode could not be played.")
        }
    }

    private func failPlayback(message: String) {
        isPlaybackRequested = false
        shouldResumeAfterInterruption = false
        pausePlayer()
        let playerPosition = clampPlaybackPosition(playerTime, to: resolvedDuration())
        if playerPosition > snapshot.position {
            snapshot.position = playerPosition
        }
        snapshot.state = .failed(message)
        markProgressBoundary()
        recordDiagnosticsEvent("playback failed: \(message)")
        publishPlaybackState()
    }

    private func recordFailedItemDiagnostics(
        _ playerItem: AVPlayerItem?,
        error: (any Error)?,
        prefix: String
    ) {
        recordDiagnosticsEvent("\(prefix) error=\(AVFoundationPlaybackDiagnosticsFormatter.errorSummary(for: error))")
        if let event = playerItem?.errorLog()?.events.last {
            recordDiagnosticsEvent(
                "\(prefix) errorLog=\(AVFoundationPlaybackDiagnosticsFormatter.errorLogSummary(for: event))"
            )
        }
        if let event = playerItem?.accessLog()?.events.last {
            recordDiagnosticsEvent(
                "\(prefix) accessLog=\(AVFoundationPlaybackDiagnosticsFormatter.accessLogSummary(for: event))"
            )
        }
    }

    func handleCurrentItemDidPlayToEnd(_ playerItem: AVPlayerItem) {
        guard player.currentItem === playerItem else {
            return
        }

        handleCurrentItemDidPlayToEnd()
    }

    func handleCurrentItemDidPlayToEnd() {
        guard !hasFinishedCurrentEpisode else {
            return
        }

        finishCurrentEpisode()
    }

    private func completeAtOutroIfNeeded(
        previousPosition: TimeInterval,
        position: TimeInterval
    ) -> Bool {
        guard !hasFinishedCurrentEpisode,
              episodeBoundaries.crossesOutro(
                  from: previousPosition,
                  to: position,
                  duration: resolvedDuration()
              )
        else {
            return false
        }

        finishCurrentEpisode()
        return true
    }

    private func finishCurrentEpisode() {
        let finishedEpisode = snapshot.currentEpisode
        let isEndOfEpisodeSleepTimer = sleepTimerMode == .endOfEpisode
        // The engine can report the end of the episode after the listener has stopped it:
        //   the clock crosses the outro cutoff
        //   the listener pauses, or the sleep timer does
        //   the crossing is reported
        let isStopped = pauseShorteningEngine != nil && !isPlaybackRequested
        let completionPolicy: PlaybackCompletionPolicy = isEndOfEpisodeSleepTimer || isStopped
            ? .stop
            : .advanceIfQueued
        hasFinishedCurrentEpisode = true
        isPlaybackRequested = false
        shouldResumeAfterInterruption = false
        if let duration = resolvedDuration() {
            snapshot.duration = duration
            snapshot.position = duration
        }
        pausePlayer()
        if isEndOfEpisodeSleepTimer {
            clearSleepTimer()
        }
        snapshot.state = snapshot.currentEpisode == nil ? .idle : .paused
        markProgressBoundary()
        publishPlaybackState()
        if let finishedEpisode {
            episodeFinishedHandler?(finishedEpisode, completionPolicy)
        }
    }

    private func clampedPosition(_ position: TimeInterval) -> TimeInterval {
        clampPlaybackPosition(position, to: resolvedDuration())
    }

    private enum SeekMode {
        case userInitiated(PlaybackSeekIntent)
        case restoredPosition
        case autoSkip

        var intent: PlaybackSeekIntent {
            switch self {
            case .userInitiated(let intent):
                intent
            case .restoredPosition:
                .restore
            case .autoSkip:
                .autoSkip
            }
        }
    }

    private func seekPlayer(to position: TimeInterval, mode: SeekMode = .userInitiated(.scrub)) {
        let clamped = clampedPosition(position)
        switch mode {
        case .autoSkip:
            pendingAutoSkipTarget = clamped
        case .userInitiated, .restoredPosition:
            pendingAutoSkipTarget = nil
        }
        latestSeekIntent = mode.intent
        let isListenerSeek = if case .userInitiated = mode { true } else { false }
        let protectedSeekGeneration = playbackPositionProtection.startSeek(
            to: clamped,
            awaitsCompletion: isListenerSeek
        )
        let itemGeneration = currentItemObservationGeneration
        if let pauseShorteningEngine {
            seeksInFlight += 1
            // The engine falls silent inside the call, and that publishes the position.
            snapshot.position = clamped
            pauseShorteningEngine.seek(to: clamped) { [weak self] finished in
                guard let self, currentItemObservationGeneration == itemGeneration else {
                    return
                }
                seeksInFlight -= 1
                if finished {
                    // The landing is exact, and the next ad can start within a removed pause of it.
                    pendingAutoSkipTarget = nil
                    playbackPositionProtection.clear()
                }
                completeProtectedSeek(
                    generation: protectedSeekGeneration,
                    finished: finished,
                    position: clamped,
                    intent: mode.intent
                )
            }
            return
        }
        let time = Self.seekTime(for: clamped, landsExactly: mode.intent.landsExactly)
        let completion: @Sendable (Bool) -> Void = { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, currentItemObservationGeneration == itemGeneration else {
                    return
                }
                seeksInFlight -= 1
                completeProtectedSeek(
                    generation: protectedSeekGeneration,
                    finished: finished,
                    position: clamped,
                    intent: mode.intent
                )
            }
        }

        seeksInFlight += 1
        if mode.intent.landsExactly {
            player.seek(
                to: time,
                toleranceBefore: .zero,
                toleranceAfter: .zero,
                completionHandler: completion
            )
        } else {
            player.seek(to: time, completionHandler: completion)
        }
    }

    /// Exact landings round up to the next tick, never down: a chapter start
    /// at 60.002 s would otherwise become 60.0017 s and read as the previous
    /// chapter after an accurate seek. Tolerant seeks keep the nearest tick.
    nonisolated static func seekTime(for seconds: TimeInterval, landsExactly: Bool) -> CMTime {
        let timescale: CMTimeScale = 600
        guard landsExactly else {
            return CMTime(seconds: seconds, preferredTimescale: timescale)
        }
        return CMTime(value: CMTimeValue((seconds * Double(timescale)).rounded(.up)), timescale: timescale)
    }

    private func completeProtectedSeek(
        generation: Int?,
        finished: Bool,
        position: TimeInterval,
        intent: PlaybackSeekIntent
    ) {
        guard let generation else {
            return
        }

        playbackPositionProtection.completeSeek(generation: generation, finished: finished)
        recordDiagnosticsEvent(
            "seek completed target=\(diagnosticsTime(position)) actual=\(diagnosticsTime(playerTime)) finished=\(finished) intent=\(intent)"
        )
        if finished {
            evaluateAutoSkip(
                previousPosition: nil,
                position: position,
                cause: .seekLanding(intent)
            )
        }
        refreshPlaybackDiagnosticsText()
    }

    @discardableResult
    private func evaluateAutoSkip(
        previousPosition: TimeInterval?,
        position: TimeInterval,
        cause: PlaybackAdSkipPolicy.EvaluationCause,
        measuredPosition: TimeInterval? = nil
    ) -> Bool {
        guard !awaitsDownloadDuration, let command = playbackAdSkipPolicy.evaluate(
            previousPosition: previousPosition,
            position: position,
            duration: resolvedDuration(),
            cause: cause
        ) else {
            return false
        }

        performAutoSkip(command, from: position, measuredPosition: measuredPosition ?? position)
        return true
    }

    private func performAutoSkip(
        _ command: PlaybackAdSkipPolicy.Command,
        from position: TimeInterval,
        measuredPosition: TimeInterval
    ) {
        guard snapshot.currentEpisode != nil else {
            return
        }

        switch command {
        case .skip(let target, let zoneID):
            currentVoiceBoostTap?.reset()
            autoSkipEventSequence += 1
            lastAutoSkipEvent = PlaybackAutoSkipEvent(zoneID: zoneID, sequence: autoSkipEventSequence)
            if episodeBoundaries.crossesOutro(
                from: position,
                to: target,
                duration: resolvedDuration()
            ), let cutoff = episodeBoundaries.outroCutoff(duration: resolvedDuration())
            {
                let cueOutcome = autoSkipCueURL == nil ? nil : PlaybackAutoSkipCueOutcome.none(.ending)
                recordDiagnosticsEvent(
                    "auto-skip zone=\(zoneID) from=\(diagnosticsTime(measuredPosition)) reached outro=\(diagnosticsTime(cutoff))\(cueOutcome?.logSuffix ?? "")"
                )
                finishCurrentEpisode()
                return
            }
            // Decided before the seek is issued, played after it, so starting
            // the cue never holds up the jump.
            let cueDecision = autoSkipCueDecision(skippingTo: target)
            seekPlayer(to: target, mode: .autoSkip)
            let cueOutcome = cueDecision.map { applyAutoSkipCueDecision($0) }
            snapshot.position = target
            markProgressBoundary()
            recordDiagnosticsEvent(
                "auto-skip zone=\(zoneID) from=\(diagnosticsTime(measuredPosition)) to=\(diagnosticsTime(target))\(cueOutcome?.logSuffix ?? "")"
            )
            publishPlaybackState()
        }
    }

    private enum AutoSkipCueDecision {
        case play(any PlaybackSkipCuePlaying)
        case silent(PlaybackAutoSkipCueOutcome.Reason)
    }

    private func autoSkipCueDecision(skippingTo target: TimeInterval) -> AutoSkipCueDecision? {
        guard autoSkipCueURL != nil else {
            return nil
        }
        if let duration = resolvedDuration(), target >= duration {
            return .silent(.ending)
        }
        guard isPlaybackRequested else {
            return .silent(.paused)
        }
        guard isAudioSessionActive else {
            return .silent(.inactive)
        }
        guard let autoSkipCue else {
            return .silent(.failed)
        }
        guard !autoSkipCue.isSounding else {
            return .silent(.busy)
        }
        return .play(autoSkipCue)
    }

    private func applyAutoSkipCueDecision(_ decision: AutoSkipCueDecision) -> PlaybackAutoSkipCueOutcome {
        switch decision {
        case .play(let cue):
            cue.play() ? .played : .none(.failed)
        case .silent(let reason):
            .none(reason)
        }
    }

    private func makeAutoSkipCueIfNeeded() {
        guard let autoSkipCueURL, autoSkipCue == nil, isAudioSessionActive else {
            return
        }

        do {
            autoSkipCue = try skipCuePlayerFactory(autoSkipCueURL)
        } catch {
            recordDiagnosticsEvent(
                "auto-skip cue unavailable error=\(AVFoundationPlaybackDiagnosticsFormatter.errorSummary(for: error))"
            )
        }
    }

    private func silenceAutoSkipCue() {
        guard let autoSkipCue, autoSkipCue.isSounding else {
            return
        }
        autoSkipCue.stop()
    }

    private func dropAutoSkipCue() {
        autoSkipCue?.stop()
        autoSkipCue = nil
    }

    var hasAutoSkipCueForTesting: Bool {
        autoSkipCue != nil
    }

    private func beginPreviewCueActivation(_ url: URL) {
        let generation = previewCueGeneration
        let activation = audioSessionActivation
        let pendingDeactivation = audioSessionDeactivationTask
        previewCueActivationTask = Task { [weak self] in
            do {
                await pendingDeactivation?.value
                _ = try await activation()
                self?.completePreviewCueActivation(generation: generation, url: url)
            } catch is CancellationError {
            } catch {
                self?.failPreviewCueActivation(generation: generation, error: error)
            }
        }
    }

    private func completePreviewCueActivation(generation: Int, url: URL) {
        guard generation == previewCueGeneration else {
            // A preview invalidated mid-flight plays nothing. Its session is released unless
            // an episode or a newer preview holds it or is taking it.
            if audioSessionActivationTask == nil,
               !isAudioSessionActive,
               !previewCueOwnsAudioSession,
               previewCueActivationTask == nil
            {
                scheduleAudioSessionDeactivation()
            }
            return
        }

        previewCueActivationTask = nil
        if !isAudioSessionActive {
            previewCueOwnsAudioSession = true
        }
        playPreviewCue(url)
    }

    private func failPreviewCueActivation(generation: Int, error: any Error) {
        guard generation == previewCueGeneration else {
            return
        }

        previewCueActivationTask = nil
        recordDiagnosticsEvent(
            "auto-skip cue preview could not activate the audio session error=\(AVFoundationPlaybackDiagnosticsFormatter.errorSummary(for: error))"
        )
    }

    private func playPreviewCue(_ url: URL) {
        guard let cue = try? skipCuePlayerFactory(url) else {
            endPreviewCue()
            return
        }

        cue.onFinish = { [weak self, weak cue] in
            guard let self, let cue, previewCue === cue else {
                return
            }
            endPreviewCue()
        }
        previewCue = cue
        if !cue.play() {
            endPreviewCue()
        }
    }

    private func endPreviewCue() {
        stopPreviewCue()
        releasePreviewOwnedAudioSessionIfIdle()
    }

    /// While an episode activation is in flight the release stays owed: its
    /// success takes the session over, and its failure or an unload comes
    /// back here.
    private func releasePreviewOwnedAudioSessionIfIdle() {
        guard previewCueOwnsAudioSession, previewCue == nil, audioSessionActivationTask == nil else {
            return
        }

        previewCueOwnsAudioSession = false
        scheduleAudioSessionDeactivation()
    }

    private func stopPreviewCue() {
        previewCue?.stop()
        previewCue = nil
    }

    /// With `sessionLost` (an interruption or a media-services reset) the system has already
    /// taken the session, so nothing is released.
    private func invalidatePreviewCue(sessionLost: Bool = false) {
        previewCueGeneration += 1
        previewCueActivationTask = nil
        if sessionLost {
            previewCueOwnsAudioSession = false
        }
        endPreviewCue()
    }

    private func shouldAcceptObservedPosition(_ position: TimeInterval) -> Bool {
        if case .failed = snapshot.state {
            return false
        }

        if let pendingAutoSkipTarget {
            guard position + Self.autoSkipSettleTolerance >= pendingAutoSkipTarget else {
                return false
            }
            self.pendingAutoSkipTarget = nil
        }

        return playbackPositionProtection.acceptsObservedPosition(position)
    }

    private func resolvedDuration() -> TimeInterval? {
        snapshot.bestFiniteDuration(
            preferring: pauseShorteningEngine?.duration ?? player.currentItem?.duration.seconds
        )
    }

    @discardableResult
    private func updateDuration(from time: CMTime?) -> Bool {
        updateDuration(from: time?.seconds)
    }

    @discardableResult
    private func updateDuration(from seconds: TimeInterval?) -> Bool {
        guard let duration = finitePositive(seconds) else {
            return false
        }

        var changed = false
        if snapshot.duration != duration {
            snapshot.duration = duration
            changed = true
        }

        let position = clampPlaybackPosition(snapshot.position, to: duration)
        if snapshot.position != position {
            snapshot.position = position
            changed = true
        }

        if changed {
            refreshOutroBoundaryObserver()
        }

        return changed
    }

    func handleObservedDuration(
        _ observedDuration: TimeInterval?,
        observationGeneration: Int
    ) {
        guard observationGeneration == currentItemObservationGeneration,
              snapshot.currentEpisode != nil
        else {
            return
        }

        if updateDuration(from: observedDuration) {
            publishPlaybackState()
        } else {
            syncObservableState()
        }

        if awaitsDownloadDuration, finitePositive(observedDuration) != nil {
            awaitsDownloadDuration = false
            evaluateAutoSkip(
                previousPosition: nil,
                position: snapshot.position,
                cause: .seekLanding(.restore)
            )
        }
    }

    private func refreshOutroBoundaryObserver() {
        if let pauseShorteningEngine {
            setBoundaries(of: pauseShorteningEngine)
            return
        }
        guard let playerItem = player.currentItem,
              let cutoff = episodeBoundaries.outroCutoff(duration: resolvedDuration())
        else {
            removeOutroBoundaryObserver()
            return
        }
        guard outroBoundaryCutoff != cutoff else {
            return
        }

        removeOutroBoundaryObserver()
        outroBoundaryCutoff = cutoff
        let generation = currentItemObservationGeneration
        let boundaryTime = CMTime(seconds: cutoff, preferredTimescale: 600)
        outroBoundaryObserver = PlayerTimeObserver(token: player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: boundaryTime)],
            queue: .main
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      isCurrentItemCallback(playerItem, generation: generation)
                else {
                    return
                }
                handleOutroBoundaryReached(
                    cutoff,
                    observationGeneration: generation
                )
            }
        })
    }

    private func removeOutroBoundaryObserver() {
        if let outroBoundaryObserver {
            player.removeTimeObserver(outroBoundaryObserver.token)
            self.outroBoundaryObserver = nil
        }
        outroBoundaryCutoff = nil
    }

    func handleOutroBoundaryReached(
        _ cutoff: TimeInterval,
        observationGeneration: Int,
        previousPosition: TimeInterval? = nil
    ) {
        guard observationGeneration == currentItemObservationGeneration,
              snapshot.currentEpisode != nil,
              !isSeekInFlight
        else {
            return
        }
        _ = completeAtOutroIfNeeded(
            previousPosition: previousPosition ?? snapshot.position,
            position: cutoff
        )
    }

    /// One observer a zone: AVPlayer tells a multi-time observer's block nothing of the time it
    /// crossed.
    private func refreshSkipZoneBoundaryObservers() {
        if let pauseShorteningEngine {
            setBoundaries(of: pauseShorteningEngine)
            return
        }
        removeSkipZoneBoundaryObservers()
        // The orphaned player's clock keeps running, so it carries no observer.
        guard let playerItem = player.currentItem,
              !needsNewPlayer,
              playbackAdSkipPolicy.isEnabled
        else {
            return
        }

        let itemGeneration = currentItemObservationGeneration
        let boundaryGeneration = skipZoneBoundaryGeneration
        skipZoneBoundaryObservers = playbackAdSkipPolicy.zones
            .filter { $0.endTime - $0.startTime > Self.shortestObservedSkipZoneLength }
            .map { zone in
                PlayerTimeObserver(token: player.addBoundaryTimeObserver(
                    forTimes: [NSValue(time: CMTime(seconds: zone.startTime, preferredTimescale: 600))],
                    queue: .main
                ) { [weak self] in
                    // Handled in the turn AVPlayer delivers it. After a hop it could run behind:
                    //   the tick's skip of the zone
                    //   the listener's chapter jump back before the start
                    //   both seeks' completions
                    MainActor.assumeIsolated {
                        guard let self,
                              self.isCurrentItemCallback(playerItem, generation: itemGeneration),
                              boundaryGeneration == self.skipZoneBoundaryGeneration
                        else {
                            return
                        }
                        self.handleSkipZoneBoundaryReached(zone, playerTime: playerItem.currentTime().seconds)
                    }
                })
            }
    }

    private func removeSkipZoneBoundaryObservers() {
        skipZoneBoundaryGeneration += 1
        for observer in skipZoneBoundaryObservers {
            player.removeTimeObserver(observer.token)
        }
        skipZoneBoundaryObservers = []
    }

    func handleSkipZoneBoundaryReached(
        _ zone: PlaybackSkipZone,
        playerTime: TimeInterval,
        previousPosition: TimeInterval? = nil
    ) {
        if case .failed = snapshot.state {
            return
        }
        let previousPosition = previousPosition ?? snapshot.position
        let position = max(playerTime, zone.startTime)
        guard snapshot.currentEpisode != nil,
              !hasFinishedCurrentEpisode,
              playbackAdSkipPolicy.isEnabled,
              playbackAdSkipPolicy.zones.contains(zone),
              !isSeekInFlight,
              previousPosition < zone.startTime,
              playerTime + Self.autoSkipSettleTolerance >= zone.startTime,
              playerTime <= zone.startTime + Self.skipZoneBoundaryLatenessLimit,
              position < zone.endTime
        else {
            return
        }

        if completeAtOutroIfNeeded(previousPosition: previousPosition, position: position) {
            return
        }
        evaluateAutoSkip(
            previousPosition: previousPosition,
            position: position,
            cause: .acceptedTick,
            measuredPosition: playerTime
        )
    }

    private var isSeekInFlight: Bool {
        seeksInFlight > 0 || pendingAutoSkipTarget != nil
    }

    private func isCurrentItemCallback(
        _ playerItem: AVPlayerItem,
        generation: Int
    ) -> Bool {
        generation == currentItemObservationGeneration
            && player.currentItem === playerItem
            && snapshot.currentEpisode != nil
    }

    var observationGenerationForTesting: Int {
        currentItemObservationGeneration
    }

    var outroBoundaryCutoffForTesting: TimeInterval? {
        outroBoundaryCutoff
    }

    var isFinishLatchedForTesting: Bool {
        hasFinishedCurrentEpisode
    }

    private func markProgressBoundary() {
        catchUpPosition(with: pauseShorteningEngine?.currentTime)
        snapshot.progressBoundaryID += 1
    }

    private func replaceSnapshot(_ snapshot: PlaybackSnapshot) {
        self.snapshot = snapshot
        syncObservableState()
    }

    private var provisionalStreamDuration: TimeInterval? {
        guard mp3StreamURL != nil else { return nil }
        if let estimate = progressiveDownload?.durationEstimate, estimate > snapshot.position {
            return estimate
        }
        guard let streamFeedDuration, streamFeedDuration > snapshot.position else { return nil }
        return streamFeedDuration
    }

    private func syncObservableState() {
        #if os(iOS)
        if fallbackTask != .invalid, !isPlaybackRequested || snapshot.state == .playing {
            endFallbackTask()
            recordDiagnosticsEvent("stream fallback background time released")
        }
        #endif
        setIfChanged(\.currentEpisode, to: snapshot.currentEpisode)
        setIfChanged(\.state, to: snapshot.state)
        setIfChanged(\.position, to: snapshot.position)
        setIfChanged(\.duration, to: snapshot.duration)
        setIfChanged(\.presentationDuration, to: snapshot.duration ?? provisionalStreamDuration)
        let normalizedProgress = snapshot.normalizedProgress
        setIfChanged(\.progress, to: normalizedProgress)
        setIfChanged(\.progressBoundaryID, to: snapshot.progressBoundaryID)
        setIfChanged(\.rate, to: snapshot.rate)
        setIfChanged(\.sleepTimerEndsAt, to: snapshot.sleepTimerEndsAt)
        setIfChanged(\.skipZones, to: snapshot.skipZones)
        playheadMirror.update(PlaybackPlayheadMirror.Reading(
            episodeID: snapshot.currentEpisode?.id,
            position: snapshot.position
        ))
        refreshPlaybackDiagnosticsText()
    }

    private func setIfChanged<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<AVFoundationPlaybackController, Value>,
        to value: Value
    ) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    private func rememberExpiredSleepTimer(mode: PlaybackSleepTimerMode, now: Date) {
        expiredSleepTimerMode = mode
        sleepTimerRearmDeadline = now.addingTimeInterval(Self.sleepTimerRearmWindow)
    }

    func rearmExpiredSleepTimerIfNeeded(now: Date) {
        guard let mode = expiredSleepTimerMode,
              let deadline = sleepTimerRearmDeadline,
              now.timeIntervalSinceReferenceDate <= deadline.timeIntervalSinceReferenceDate
        else {
            clearExpiredSleepTimerRearm()
            return
        }

        clearExpiredSleepTimerRearm()
        setSleepTimer(mode: mode, now: now)
    }

    private func clearExpiredSleepTimerRearm() {
        expiredSleepTimerMode = nil
        sleepTimerRearmDeadline = nil
    }

    private func clearSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerMode = .off
        snapshot.sleepTimerEndsAt = nil
        syncObservableState()
    }

    private func publishPlaybackState() {
        defer {
            syncObservableState()
        }

        guard snapshot.currentEpisode != nil else {
            mediaSession.clear()
            return
        }

        let duration = resolvedDuration()
        if let duration {
            snapshot.duration = duration
            snapshot.position = clampPlaybackPosition(snapshot.position, to: duration)
        } else if !snapshot.position.isFinite {
            snapshot.position = 0
        }

        let shownDuration = duration ?? provisionalStreamDuration
        mediaSession.publish(snapshot, resolvedDuration: shownDuration)
        if pauseShorteningEngine != nil {
            publishedPosition = (snapshot.position, .now, shownDuration)
        }
    }

    private func recordDiagnosticsEvent(_ event: @autoclosure () -> String) {
        guard isPlaybackDiagnosticsEnabled || eventLogHandler != nil else {
            return
        }

        let message = event()
        if let eventLogHandler {
            let source = currentItemSourceIdentity.map { $0.kind == .localFile ? "local" : "stream" } ?? "none"
            let transport = pauseShorteningEngine.map {
                " transport=\(AVFoundationPlaybackDiagnosticsFormatter.transport($0))"
            } ?? ""
            eventLogHandler(
                "\(Date.now.ISO8601Format()) episode=\(snapshot.currentEpisode?.id.rawValue ?? "none") source=\(source)\(transport) position=\(diagnosticsTime(snapshot.position)) duration=\(diagnosticsTime(resolvedDuration() ?? 0)) \(message)"
            )
        }
        guard isPlaybackDiagnosticsEnabled else {
            return
        }
        let timestamp = Date.now.formatted(.dateTime.hour().minute().second())
        playbackDiagnosticsEvents.append("[\(timestamp)] \(message)")
        if playbackDiagnosticsEvents.count > 80 {
            playbackDiagnosticsEvents.removeFirst(playbackDiagnosticsEvents.count - 80)
        }
    }

    private func refreshPlaybackDiagnosticsText() {
        guard isPlaybackDiagnosticsEnabled else {
            if !playbackDiagnosticsText.isEmpty {
                playbackDiagnosticsText = ""
            }
            return
        }

        let text = AVFoundationPlaybackDiagnosticsFormatter.text(
            snapshot: snapshot,
            player: player,
            item: player.currentItem,
            pauseShorteningEngine: pauseShorteningEngine,
            isPlaybackRequested: isPlaybackRequested,
            isAudioSessionActive: isAudioSessionActive,
            protectedPlaybackPosition: playbackPositionProtection.position,
            automaticTransientFailureRetryCount: playbackFailureRecoveryPolicy.automaticTransientFailureRetryCount,
            automaticTransientFailureRetryLimit: PlaybackFailureRecoveryPolicy.automaticTransientFailureRetryLimit,
            events: playbackDiagnosticsEvents
        )
        if playbackDiagnosticsText != text {
            playbackDiagnosticsText = text
        }
    }

    private func diagnosticsTime(_ value: TimeInterval?) -> String {
        AVFoundationPlaybackDiagnosticsFormatter.time(value)
    }

    private var diagnosticsTimeControlStatus: String {
        AVFoundationPlaybackDiagnosticsFormatter.timeControlStatus(player.timeControlStatus)
    }

    private func beginAudioSessionActivation() {
        guard audioSessionActivationTask == nil else {
            return
        }

        audioSessionActivationGeneration += 1
        let generation = audioSessionActivationGeneration
        let activation = audioSessionActivation
        let pendingDeactivation = audioSessionDeactivationTask
        snapshot.state = .loading
        publishPlaybackState()

        audioSessionActivationTask = Task { [weak self] in
            do {
                // A release still in flight from the previous unload has to reach
                // the media server before this activation does.
                await pendingDeactivation?.value
                let didRetry = try await activation()
                self?.completeAudioSessionActivation(
                    generation: generation,
                    didRetry: didRetry
                )
            } catch is CancellationError {
            } catch {
                self?.completeAudioSessionActivation(
                    generation: generation,
                    error: error
                )
            }
        }
    }

    private func completeAudioSessionActivation(
        generation: Int,
        didRetry: Bool
    ) {
        guard generation == audioSessionActivationGeneration else {
            // This task activated the session for a generation invalidated mid-flight. Unless a
            // newer activation or a preview owns it, release it, or the system session stays
            // active while `isAudioSessionActive` is false.
            if audioSessionActivationTask == nil,
               !isAudioSessionActive,
               previewCueActivationTask == nil,
               !previewCueOwnsAudioSession
            {
                scheduleAudioSessionDeactivation()
            }
            return
        }

        audioSessionActivationTask = nil
        isAudioSessionActive = true
        previewCueOwnsAudioSession = false
        if didRetry {
            recordDiagnosticsEvent("audio session activated after retry")
        }
        // After the play request, so opening the cue never delays the episode.
        defer { makeAutoSkipCueIfNeeded() }
        guard isPlaybackRequested, snapshot.currentEpisode != nil else {
            return
        }
        requestPlaybackForCurrentItem()
    }

    private func completeAudioSessionActivation(
        generation: Int,
        error: any Error
    ) {
        guard generation == audioSessionActivationGeneration else {
            return
        }

        audioSessionActivationTask = nil
        isAudioSessionActive = false
        releasePreviewOwnedAudioSessionIfIdle()
        recordDiagnosticsEvent("audio session activation retry failed: \(error.localizedDescription)")
        guard isPlaybackRequested else {
            return
        }
        failPlayback(message: "Unable to activate audio session: \(error.localizedDescription)")
    }

    private func invalidateAudioSessionActivation() {
        audioSessionActivationGeneration += 1
        audioSessionActivationTask?.cancel()
        audioSessionActivationTask = nil
    }

    var currentPlayerRate: Float {
        player.rate
    }

    var currentPlayerDefaultRate: Float {
        player.defaultRate
    }

    var allowsExternalPlayback: Bool {
        player.allowsExternalPlayback
    }

    private func deactivateAudioSession() {
        dropAutoSkipCue()
        guard isAudioSessionActive else {
            return
        }

        isAudioSessionActive = false
        scheduleAudioSessionDeactivation()
    }

    private func scheduleAudioSessionDeactivation() {
        let deactivation = audioSessionDeactivation
        let previousDeactivation = audioSessionDeactivationTask
        audioSessionDeactivationTask = Task {
            // Two stale activations can each schedule a release; they reach
            // the media server in order, and a later load waits on the last.
            await previousDeactivation?.value
            do {
                try await deactivation()
            } catch {
                Self.logger.debug(
                    "Audio session deactivation failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
}
