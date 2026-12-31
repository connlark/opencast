import Foundation
@preconcurrency import MediaPlayer
import OpenCastCore
import Testing
@testable import OpenCastPlayback

@MainActor
@Suite
struct AVFoundationPlaybackControllerTests {
    @Test("Repeated pause requests invalidate temporary pause ownership", arguments: ["pause", "route", "interruption"])
    func playbackIntentRevisionWhilePaused(source: String) throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(episode(duration: 240))
        controller.pause()
        let revision = controller.playbackIntentRevision
        switch source {
        case "route": controller.handleAudioSessionOldDeviceUnavailable()
        case "interruption": controller.handleAudioSessionInterruptionBegan()
        default: controller.pause()
        }
        #expect(controller.state == .paused)
        #expect(controller.playbackIntentRevision > revision)
    }

    @Test(
        "Explicit seeks invalidate temporary pause ownership; the ad skipper and position restore do not",
        arguments: zip(
            [PlaybackSeekIntent.scrub, .skipButton, .chapter, .autoSkip, .restore],
            [true, true, true, false, false]
        )
    )
    func playbackIntentRevisionFollowsExplicitSeeks(intent: PlaybackSeekIntent, supersedes: Bool) throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(episode(duration: 240))
        controller.pause()
        let revision = controller.playbackIntentRevision
        controller.seek(to: 30, intent: intent)
        #expect((controller.playbackIntentRevision > revision) == supersedes)
    }

    @Test("A skip invalidates temporary pause ownership")
    func playbackIntentRevisionFollowsSkips() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(episode(duration: 240))
        controller.pause()
        let revision = controller.playbackIntentRevision
        controller.skip(by: 15)
        #expect(controller.playbackIntentRevision > revision)
    }

    @Test("Play and same-episode replacement invalidate temporary pause ownership")
    func playbackIntentRevisionTracksCommands() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        let current = episode(duration: 240)
        try controller.load(current)
        var revision = controller.playbackIntentRevision
        controller.play()
        #expect(controller.playbackIntentRevision > revision)
        controller.pause()
        revision = controller.playbackIntentRevision
        controller.unload()
        #expect(controller.playbackIntentRevision > revision)
        revision = controller.playbackIntentRevision
        try controller.load(current)
        #expect(controller.playbackIntentRevision > revision)
    }

    @Test("Source and skip events are logged without opening playback diagnostics")
    func eventLogRecordsSourceAndSkip() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        var events: [String] = []
        controller.setEventLogHandler { events.append($0) }
        let current = episode(duration: 240)
        try controller.load(current, startPosition: 30)
        #expect(events.contains { $0.contains("source=stream") && $0.contains("loaded episode") })
        #expect(controller.useDownloadedAudio(at: URL(filePath: "/tmp/logged-download.m4a"), for: current.id))
        controller.setSkipZones([PlaybackSkipZone(id: 1, startTime: 30, endTime: 40)])
        controller.handleObservedDuration(240, observationGeneration: controller.observationGenerationForTesting)
        #expect(events.contains {
            $0.contains("source=local") && $0.contains("auto-skip zone=1") && $0.contains("to=40")
        })
        #expect(controller.playbackDiagnosticsText.isEmpty)
    }

    @Test("Download handoff preserves pause, speed, position, and sleep timer", arguments: [
        PlaybackSleepTimerMode.endOfEpisode, .duration(600)
    ])
    func downloadedAudioPreservesSession(timer: PlaybackSleepTimerMode) throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        let current = episode(duration: 240)
        try controller.load(current, startPosition: 30)
        controller.setRate(1.5)
        controller.setSleepTimer(mode: timer)
        let timerEnd = controller.sleepTimerEndsAt
        let localURL = URL(filePath: "/tmp/download-handoff.m4a")
        controller.setSkipZones([PlaybackSkipZone(id: 1, startTime: 50, endTime: 70)])

        #expect(controller.useDownloadedAudio(at: localURL, for: current.id))
        #expect(controller.currentItemSourceIdentity?.assetURL == localURL)
        #expect(controller.state == .paused)
        #expect(controller.position == 30)
        #expect(controller.rate == 1.5)
        #expect(controller.sleepTimerMode == timer)
        #expect(controller.sleepTimerEndsAt == timerEnd)
        #expect(controller.skipZones.isEmpty)
        #expect(!controller.useDownloadedAudio(at: localURL, for: current.id))
        #expect(!controller.useDownloadedAudio(at: URL(filePath: "/tmp/other.m4a"), for: EpisodeID(rawValue: "other")))
    }

    @Test("External playback stays off so AirPlay receivers get audio, not a video surface")
    func externalPlaybackIsDisabled() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        #expect(!controller.allowsExternalPlayback)

        let current = episode(duration: 240)
        try controller.load(current, startPosition: 30)
        #expect(controller.useDownloadedAudio(at: URL(filePath: "/tmp/external-playback.m4a"), for: current.id))
        #expect(!controller.allowsExternalPlayback)

        controller.setPlaybackDiagnosticsEnabled(true)
        let diagnostics = controller.playbackDiagnosticsText
        #expect(diagnostics.contains("player.allowsExternalPlayback: false"))
        #expect(diagnostics.contains("player.isExternalPlaybackActive: false"))
        #expect(diagnostics.contains("item.audioMix: true"))
    }

    @Test("Download handoff resumes a buffered play request on real local audio")
    func downloadedAudioResumesBufferedPlayback() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer { AVFoundationPlaybackTestGate.release() }
        let localURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a", settings: VoiceBoostAudioFixture.aacSettings(), duration: 8
        )
        defer { try? FileManager.default.removeItem(at: localURL) }
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        let current = episode(duration: 8)
        try controller.load(current, startPosition: 2)
        controller.play()
        controller.handleCurrentItemPlaybackStalled()
        #expect(controller.state == .buffering)

        #expect(controller.useDownloadedAudio(at: localURL, for: current.id))
        let state = try await waitForPlaybackState(in: controller) { $0 == .playing }
        #expect(state == .playing)
        #expect(controller.position >= 2)
        #expect(controller.currentItemSourceIdentity?.assetURL == localURL)
    }

    @Test("A replacement download at the same URL loads the new audio timeline")
    func downloadedAudioReplacesFileAtSameURL() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer { AVFoundationPlaybackTestGate.release() }
        let localURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a", settings: VoiceBoostAudioFixture.aacSettings(), duration: 8
        )
        let replacementURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a", settings: VoiceBoostAudioFixture.aacSettings(), duration: 12
        )
        defer {
            try? FileManager.default.removeItem(at: localURL)
            try? FileManager.default.removeItem(at: replacementURL)
        }
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        var current = episode(duration: 8)
        current.audioURL = localURL
        try controller.load(current, startPosition: 2)
        controller.play()
        let initialState = try await waitForPlaybackState(in: controller) { $0 == .playing }
        #expect(initialState == .playing)
        controller.pause()
        #expect(!controller.useDownloadedAudio(at: localURL, for: current.id))

        try Data(contentsOf: replacementURL).write(to: localURL, options: .atomic)
        #expect(controller.useDownloadedAudio(at: localURL, for: current.id))
        #expect(controller.state == .paused)
        #expect(controller.position >= 2)
        controller.play()
        let replacementState = try await waitForPlaybackState(in: controller) { $0 == .playing }
        #expect(replacementState == .playing)
        let itemDuration = try #require(controller.currentItemSourceIdentity?.itemDuration)
        #expect(abs(itemDuration - 12) < 0.05)
        #expect(!controller.useDownloadedAudio(at: localURL, for: current.id))
    }

    @Test("Download handoff during an interruption preserves the system resume decision", arguments: [true, false])
    func downloadedAudioPreservesInterruption(shouldResume: Bool) throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        let current = episode(duration: 240)
        try controller.load(current, startPosition: 30)
        controller.isAudioSessionActive = true
        controller.play()
        controller.handleAudioSessionInterruptionBegan()

        #expect(controller.useDownloadedAudio(at: URL(filePath: "/tmp/interrupted-download.m4a"), for: current.id))
        #expect(controller.state == .paused)
        controller.handleAudioSessionInterruptionEnded(shouldResume: shouldResume)
        #expect(shouldResume ? controller.state != .paused : controller.state == .paused)
    }

    @Test
    func loadThrowsForMissingAudioURL() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }

        let missingAudioEpisode = Episode(
            id: EpisodeID(rawValue: "missing-audio"),
            podcastID: PodcastID(rawValue: "podcast"),
            podcastTitle: "Podcast",
            title: "Missing Audio",
            duration: 120,
            audioURL: nil
        )

        #expect(throws: OpenCastCoreError.self) {
            try controller.load(missingAudioEpisode)
        }
    }

    @Test
    func unplayableLocalFileMovesToFailedState() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }

        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "opencast-invalid-playback-fixture.m4a")
        try Data("not an audio file".utf8).write(to: fileURL, options: .atomic)

        let controller = AVFoundationPlaybackController()
        let invalidEpisode = Episode(
            id: EpisodeID(rawValue: "invalid-audio"),
            podcastID: PodcastID(rawValue: "podcast"),
            podcastTitle: "Podcast",
            title: "Invalid Audio",
            duration: 120,
            audioURL: fileURL
        )
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fileURL)
        }

        try controller.load(invalidEpisode)
        controller.play()

        let state = try await waitForTerminalPlaybackState(in: controller)
        guard case .failed(let message) = state else {
            Issue.record("Expected failed playback state, got \(state).")
            return
        }
        #expect(message.contains("could not be played"))
        #expect(controller.snapshot.progressBoundaryID > 0)

        controller.handleAudioSessionOldDeviceUnavailable()
        #expect(controller.snapshot.state == state)
    }

    @Test
    func retryAfterFailedLocalFileRebuildsPlaybackItem() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }

        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "opencast-retry-playback-\(UUID().uuidString).m4a")
        let validFixtureURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a",
            settings: VoiceBoostAudioFixture.aacSettings(),
            duration: 4
        )
        try Data("not an audio file".utf8).write(to: fileURL, options: .atomic)

        let controller = AVFoundationPlaybackController()
        let episode = Episode(
            id: EpisodeID(rawValue: "retry-audio"),
            podcastID: PodcastID(rawValue: "podcast"),
            podcastTitle: "Podcast",
            title: "Retry Audio",
            duration: 4,
            audioURL: fileURL
        )
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: validFixtureURL)
        }

        try controller.load(episode, startPosition: 2)
        controller.play()

        let failedState = try await waitForTerminalPlaybackState(in: controller)
        guard case .failed = failedState else {
            Issue.record("Expected failed playback state before retry, got \(failedState).")
            return
        }
        #expect(controller.snapshot.position >= 2)

        try Data(contentsOf: validFixtureURL).write(to: fileURL, options: .atomic)
        controller.play()

        let recoveredState = try await waitForPlaybackState(in: controller) { state in
            state == .playing
        }
        #expect(recoveredState == .playing)
        #expect(controller.snapshot.position >= 2)
    }

    @Test
    func nowPlayingRateIsZeroWhileBuffering() throws {
        let builder = NowPlayingInfoBuilder()
        let snapshot = PlaybackSnapshot(
            state: .buffering,
            currentEpisode: episode(duration: 240),
            position: 30,
            duration: 240,
            rate: 1.5
        )

        let info = try #require(builder.info(for: snapshot, resolvedDuration: nil, artwork: nil))

        #expect(floatValue(info[MPNowPlayingInfoPropertyPlaybackRate]) == 0)
    }

    @Test
    func oldDeviceUnavailablePausesAndDoesNotRequestResume() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }

        try controller.load(episode(duration: 240))
        controller.play()
        controller.handleAudioSessionInterruptionBegan()
        let boundaryBeforeRouteChange = controller.snapshot.progressBoundaryID
        controller.handleAudioSessionOldDeviceUnavailable()

        #expect(controller.snapshot.state == .paused)
        #expect(controller.snapshot.progressBoundaryID == boundaryBeforeRouteChange + 1)

        controller.handleAudioSessionInterruptionEnded(shouldResume: true)

        #expect(controller.snapshot.state == .paused)
    }

    @Test
    func explicitPauseDuringInterruptionRevokesResumeIntent() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }

        try controller.load(episode(duration: 240))
        controller.isAudioSessionActive = true
        controller.play()
        controller.handleAudioSessionInterruptionBegan()
        controller.pause()
        controller.handleAudioSessionInterruptionEnded(shouldResume: true)

        #expect(controller.snapshot.state == .paused)
    }

    @Test(arguments: [true, false])
    func bufferingInterruptionResumesOnlyWhenOperatingSystemRequestsIt(
        operatingSystemShouldResume: Bool
    ) async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let probe = AudioSessionActivationProbe(outcomes: [.success])
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await probe.activate() }
        )
        defer {
            controller.unload()
        }

        try controller.load(episode(duration: 240))
        controller.isAudioSessionActive = true
        controller.play()
        #expect(controller.snapshot.state == .buffering)

        controller.handleAudioSessionInterruptionBegan()
        #expect(controller.snapshot.state == .paused)

        controller.handleAudioSessionInterruptionEnded(
            shouldResume: operatingSystemShouldResume
        )

        if operatingSystemShouldResume {
            try await waitForActivationCalls(1, probe: probe)
            #expect(controller.snapshot.state == .loading)
        } else {
            #expect(controller.snapshot.state == .paused)
            #expect(await probe.recordedCallCount() == 0)
        }
    }

    @Test
    func interruptionMarksAudioSessionInactive() {
        let controller = AVFoundationPlaybackController()
        controller.isAudioSessionActive = true

        controller.handleAudioSessionInterruptionBegan()

        #expect(!controller.isAudioSessionActive)
    }

    @Test
    func unloadReleasesAudioSessionAsynchronouslyAndBeforeReactivation() async throws {
        let activationProbe = AudioSessionActivationProbe(outcomes: [.success])
        let deactivationProbe = AudioSessionDeactivationProbe()
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await activationProbe.activate() },
            audioSessionDeactivation: { await deactivationProbe.deactivate() }
        )
        defer {
            controller.unload()
        }

        try controller.load(episode(duration: 240))
        controller.isAudioSessionActive = true

        controller.unload()

        #expect(!controller.isAudioSessionActive)
        try await waitUntil { await deactivationProbe.recordedCallCount() == 1 }

        try controller.load(episode(duration: 240))
        controller.play()
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(await activationProbe.recordedCallCount() == 0)

        await deactivationProbe.release()
        try await waitForActivationCalls(1, probe: activationProbe)
        await activationProbe.releaseCalls(through: 1)
        try await waitUntil { controller.isAudioSessionActive }
    }

    @Test
    func backToBackReleasesRunInOrderAndTheNextActivationWaitsForTheLast() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let activationProbe = AudioSessionActivationProbe(outcomes: [.success])
        let deactivationProbe = AudioSessionDeactivationProbe()
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await activationProbe.activate() },
            audioSessionDeactivation: { await deactivationProbe.deactivate() }
        )
        defer {
            controller.unload()
        }

        for _ in 0..<2 {
            try controller.load(episode(duration: 240))
            controller.isAudioSessionActive = true
            controller.unload()
        }
        try await waitUntil { await deactivationProbe.recordedCallCount() == 1 }
        try controller.load(episode(duration: 240))
        controller.play()
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(await deactivationProbe.recordedCallCount() == 1)
        #expect(await activationProbe.recordedCallCount() == 0)

        await deactivationProbe.releaseCalls(through: 1)
        try await waitUntil { await deactivationProbe.recordedCallCount() == 2 }
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(await deactivationProbe.recordedFinishedCountsAtStart() == [0, 1])
        #expect(await activationProbe.recordedCallCount() == 0)

        await deactivationProbe.release()
        try await waitForActivationCalls(1, probe: activationProbe)
        await activationProbe.releaseCalls(through: 1)
        try await waitUntil { controller.isAudioSessionActive }
    }

    @Test
    func playbackStallTransitionsToBufferingWithAutomaticWaitingEnabled() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let controller = AVFoundationPlaybackController()
        var startBehaviors: [PlaybackStartBehavior] = []
        controller.playbackStartBehaviorObserver = { startBehaviors.append($0) }
        defer {
            controller.unload()
        }

        try controller.load(episode(duration: 240))
        controller.setRate(1.5)
        controller.play()
        controller.handleCurrentItemPlaybackStalled()

        #expect(controller.snapshot.state == .buffering)
        #expect(controller.automaticallyWaitsToMinimizeStalling)
        #expect(controller.currentPlayerDefaultRate == 1.5)
        #expect(startBehaviors.last == .automaticBufferWaiting)
        #expect(!startBehaviors.dropLast().contains(.automaticBufferWaiting))
    }

    @Test(arguments: [true, false])
    func playingInterruptionResumesOnlyWhenOperatingSystemRequestsIt(
        operatingSystemShouldResume: Bool
    ) async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let fixtureURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a",
            settings: VoiceBoostAudioFixture.aacSettings(),
            duration: 4
        )
        let probe = AudioSessionActivationProbe(outcomes: [.success])
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await probe.activate() }
        )
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fixtureURL)
        }

        try controller.load(playbackEpisode(audioURL: fixtureURL))
        controller.isAudioSessionActive = true
        controller.play()
        _ = try await waitForPlaybackState(in: controller) { $0 == .playing }

        controller.handleAudioSessionInterruptionBegan()
        controller.handleAudioSessionInterruptionEnded(
            shouldResume: operatingSystemShouldResume
        )

        if operatingSystemShouldResume {
            try await waitForActivationCalls(1, probe: probe)
            await probe.releaseCalls(through: 1)
            #expect(try await waitForPlaybackState(in: controller) { $0 == .playing } == .playing)
        } else {
            #expect(controller.snapshot.state == .paused)
            #expect(await probe.recordedCallCount() == 0)
        }
    }

    @Test("A media services reset while playing resumes the episode on a new player item")
    func mediaServicesResetWhilePlayingResumesOnNewItem() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let fixtureURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a",
            settings: VoiceBoostAudioFixture.aacSettings(),
            duration: 180
        )
        let probe = AudioSessionActivationProbe(outcomes: [.success])
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await probe.activate() }
        )
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fixtureURL)
        }
        try controller.load(Episode(
            id: EpisodeID(rawValue: "media-services-reset"),
            podcastID: PodcastID(rawValue: "podcast"),
            podcastTitle: "Podcast",
            title: "Media Services Reset",
            duration: 180,
            audioURL: fixtureURL
        ))
        controller.isAudioSessionActive = true
        controller.play()
        try #require(try await waitForPlaybackState(in: controller) { $0 == .playing } == .playing)
        let generationBeforeReset = controller.currentItemGeneration

        controller.handleAudioSessionMediaServicesWereReset()

        try await waitForActivationCalls(1, probe: probe)
        await probe.releaseCalls(through: 1)
        #expect(try await waitForPlaybackState(in: controller) { $0 == .playing } == .playing)
        #expect(controller.currentItemGeneration != generationBeforeReset)
        let resumedPosition = controller.snapshot.position
        try await waitUntil { controller.snapshot.position > resumedPosition }
    }

    @Test(arguments: [true, false])
    func pausedInterruptionNeverResumes(
        operatingSystemShouldResume: Bool
    ) async throws {
        let probe = AudioSessionActivationProbe(outcomes: [.success])
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await probe.activate() }
        )
        defer {
            controller.unload()
        }

        try controller.load(episode(duration: 240))
        controller.handleAudioSessionInterruptionBegan()
        controller.handleAudioSessionInterruptionEnded(
            shouldResume: operatingSystemShouldResume
        )

        #expect(controller.snapshot.state == .paused)
        #expect(await probe.recordedCallCount() == 0)
    }

    @Test
    func audioSessionActivationCompletesBeforePlayerStarts() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let fixtureURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a",
            settings: VoiceBoostAudioFixture.aacSettings(),
            duration: 4
        )
        let probe = AudioSessionActivationProbe(outcomes: [.success])
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await probe.activate() }
        )
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fixtureURL)
        }

        try controller.load(playbackEpisode(audioURL: fixtureURL))
        controller.play()
        try await waitForActivationCalls(1, probe: probe)

        #expect(controller.snapshot.state == .loading)
        #expect(controller.currentPlayerRate == 0)

        await probe.releaseCalls(through: 1)
        let state = try await waitForPlaybackState(in: controller) { $0 == .playing }

        #expect(state == .playing)
        #expect(controller.currentPlayerRate > 0)
    }

    @Test
    func audioSessionActivationFailureCanRetryPlayback() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let fixtureURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a",
            settings: VoiceBoostAudioFixture.aacSettings(),
            duration: 4
        )
        let probe = AudioSessionActivationProbe(outcomes: [.failure, .success])
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await probe.activate() }
        )
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fixtureURL)
        }

        try controller.load(playbackEpisode(audioURL: fixtureURL))
        controller.play()
        try await waitForActivationCalls(1, probe: probe)
        await probe.releaseCalls(through: 1)

        let failedState = try await waitForTerminalPlaybackState(in: controller)
        guard case .failed = failedState else {
            Issue.record("Expected activation failure, got \(failedState).")
            return
        }

        controller.play()
        try await waitForActivationCalls(2, probe: probe)
        await probe.releaseCalls(through: 2)

        let recoveredState = try await waitForPlaybackState(in: controller) { $0 == .playing }
        #expect(recoveredState == .playing)
    }

    @Test(arguments: [true, false])
    func loadingInterruptionResumesOnlyWhenOperatingSystemRequestsIt(
        operatingSystemShouldResume: Bool
    ) async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let fixtureURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a",
            settings: VoiceBoostAudioFixture.aacSettings(),
            duration: 4
        )
        let probe = AudioSessionActivationProbe(outcomes: [.success, .success])
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await probe.activate() }
        )
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fixtureURL)
        }

        try controller.load(playbackEpisode(audioURL: fixtureURL))
        controller.play()
        try await waitForActivationCalls(1, probe: probe)

        controller.handleAudioSessionInterruptionBegan()
        #expect(controller.snapshot.state == .paused)
        controller.handleAudioSessionInterruptionEnded(
            shouldResume: operatingSystemShouldResume
        )
        if operatingSystemShouldResume {
            try await waitForActivationCalls(2, probe: probe)
            await probe.releaseCalls(through: 2)
            let state = try await waitForPlaybackState(in: controller) { $0 == .playing }
            #expect(state == .playing)
        } else {
            #expect(controller.snapshot.state == .paused)
            #expect(await probe.recordedCallCount() == 1)
        }
    }

    @Test
    func toggleDuringActivationPausesWithoutLateStart() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let fixtureURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a",
            settings: VoiceBoostAudioFixture.aacSettings(),
            duration: 4
        )
        let probe = AudioSessionActivationProbe(outcomes: [.success])
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await probe.activate() }
        )
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fixtureURL)
        }

        try controller.load(playbackEpisode(audioURL: fixtureURL))
        controller.play()
        try await waitForActivationCalls(1, probe: probe)
        #expect(controller.snapshot.state == .loading)

        controller.togglePlayPause()
        await probe.releaseCalls(through: 1)
        try await waitUntil { controller.isAudioSessionActive }

        #expect(controller.snapshot.state == .paused)
        #expect(controller.currentPlayerRate == 0)
    }

    @Test
    func rateChangeDuringActivationDoesNotStartPlayer() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer {
            AVFoundationPlaybackTestGate.release()
        }
        let fixtureURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a",
            settings: VoiceBoostAudioFixture.aacSettings(),
            duration: 4
        )
        let probe = AudioSessionActivationProbe(outcomes: [.success])
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            audioSessionActivation: { try await probe.activate() }
        )
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fixtureURL)
        }

        try controller.load(playbackEpisode(audioURL: fixtureURL))
        controller.play()
        try await waitForActivationCalls(1, probe: probe)

        controller.setRate(2)

        #expect(controller.snapshot.rate == 2)
        #expect(controller.currentPlayerRate == 0)

        await probe.releaseCalls(through: 1)
        let state = try await waitForPlaybackState(in: controller) { $0 == .playing }
        #expect(state == .playing)
        #expect(controller.currentPlayerRate == 2)
    }

    @Test
    func protectedPlaybackPositionRejectsStaleObservationUntilSeekTargetAppears() {
        var protection = PlaybackPositionProtection()

        guard let firstGeneration = protection.startSeek(to: 45, awaitsCompletion: false) else {
            Issue.record("Expected seek to return a protection generation.")
            return
        }
        let acceptsInitialStalePosition = protection.acceptsObservedPosition(0.2)
        #expect(!acceptsInitialStalePosition)
        #expect(protection.position == 45)

        protection.completeSeek(generation: firstGeneration, finished: true)
        let acceptsStalePositionAfterSeekCompletion = protection.acceptsObservedPosition(0.2)
        #expect(!acceptsStalePositionAfterSeekCompletion)
        let acceptsSettledPosition = protection.acceptsObservedPosition(45.4)
        #expect(acceptsSettledPosition)
        #expect(protection.position == nil)

        guard let oldGeneration = protection.startSeek(to: 30, awaitsCompletion: false),
              let currentGeneration = protection.startSeek(to: 80, awaitsCompletion: false)
        else {
            Issue.record("Expected overlapping seeks to return protection generations.")
            return
        }

        protection.completeSeek(generation: oldGeneration, finished: true)
        let acceptsOldSeekTarget = protection.acceptsObservedPosition(30)
        #expect(!acceptsOldSeekTarget)

        protection.completeSeek(generation: currentGeneration, finished: false)
        let acceptsAfterCancelledSeek = protection.acceptsObservedPosition(30)
        #expect(acceptsAfterCancelledSeek)

        _ = protection.startSeek(to: 0, awaitsCompletion: false)
        let acceptsPreviousPositionAfterZeroSeek = protection.acceptsObservedPosition(60)
        #expect(!acceptsPreviousPositionAfterZeroSeek)
        let acceptsSettledZeroPosition = protection.acceptsObservedPosition(0.2)
        #expect(acceptsSettledZeroPosition)
    }

    @Test
    func protectedPlaybackPositionExpiresAfterTenRejectedTicks() {
        let start = ContinuousClock.now
        var protection = PlaybackPositionProtection()
        _ = protection.startSeek(to: 45, awaitsCompletion: false, now: start)

        for rejection in 1..<10 {
            let accepted = protection.acceptsObservedPosition(
                0,
                now: start.advanced(by: .milliseconds(rejection * 100))
            )
            #expect(!accepted)
        }

        let acceptedAfterTenRejections = protection.acceptsObservedPosition(
            0,
            now: start.advanced(by: .seconds(1))
        )
        #expect(acceptedAfterTenRejections)
        #expect(protection.position == nil)
    }

    @Test
    func protectedPlaybackPositionExpiresAfterFiveSeconds() {
        let start = ContinuousClock.now
        var protection = PlaybackPositionProtection()
        _ = protection.startSeek(to: 45, awaitsCompletion: false, now: start)

        let acceptedBeforeExpiry = protection.acceptsObservedPosition(
            0,
            now: start.advanced(by: .milliseconds(4_999))
        )
        #expect(!acceptedBeforeExpiry)
        let acceptedAtExpiry = protection.acceptsObservedPosition(
            0,
            now: start.advanced(by: .seconds(5))
        )
        #expect(acceptedAtExpiry)
    }

    @Test
    func protectedPlaybackPositionStillAcceptsNormalSettleBeforeExpiry() {
        let start = ContinuousClock.now
        var protection = PlaybackPositionProtection()
        _ = protection.startSeek(to: 45, awaitsCompletion: false, now: start)

        let acceptedStalePosition = protection.acceptsObservedPosition(
            0,
            now: start.advanced(by: .milliseconds(4_900))
        )
        #expect(!acceptedStalePosition)
        let acceptedSettledPosition = protection.acceptsObservedPosition(
            45.4,
            now: start.advanced(by: .milliseconds(4_950))
        )
        #expect(acceptedSettledPosition)
        #expect(protection.position == nil)
    }

    @Test
    func endOfEpisodeRemainingTimeTracksSeekAndRateWithoutWallClockDeadline() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 600))

        let initialNow = Date(timeIntervalSince1970: 1_000)
        controller.setSleepTimer(mode: .endOfEpisode, now: initialNow)

        #expect(controller.sleepTimerMode == .endOfEpisode)
        #expect(controller.sleepTimerEndsAt == nil)
        #expect(controller.sleepTimerRemaining(at: initialNow) == 600)

        controller.seek(to: 120)
        #expect(controller.sleepTimerRemaining(at: initialNow) == 480)

        controller.setRate(2)
        #expect(controller.sleepTimerRemaining(at: initialNow) == 240)
    }

    @Test
    func fixedDurationTimerExtendsFromItsRemainingTime() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 600))

        let armedAt = Date(timeIntervalSince1970: 1_000)
        controller.setSleepTimer(mode: .duration(600), now: armedAt)

        let extendedAt = armedAt.addingTimeInterval(60)
        controller.extendSleepTimer(by: 900, now: extendedAt)

        #expect(controller.sleepTimerMode == .duration(1_440))
        #expect(controller.sleepTimerEndsAt == armedAt.addingTimeInterval(1_500))
        #expect(controller.sleepTimerRemaining(at: extendedAt) == 1_440)
    }

    @Test
    func extendSleepTimerIgnoresOffAndEndOfEpisode() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 600))
        let now = Date(timeIntervalSince1970: 1_000)

        controller.extendSleepTimer(by: 900, now: now)

        #expect(controller.sleepTimerMode == .off)
        #expect(controller.sleepTimerEndsAt == nil)

        controller.setSleepTimer(mode: .endOfEpisode, now: now)
        controller.extendSleepTimer(by: 900, now: now)

        #expect(controller.sleepTimerMode == .endOfEpisode)
        #expect(controller.sleepTimerEndsAt == nil)
        #expect(controller.sleepTimerRemaining(at: now) == 600)
    }

    @Test
    func endOfEpisodeRemainsArmedWhilePausedPastItsInitialEstimate() async throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 0.02))
        controller.setSleepTimer(mode: .endOfEpisode)

        try await Task.sleep(for: .milliseconds(100))

        #expect(controller.sleepTimerMode == .endOfEpisode)
        #expect(controller.sleepTimerRemaining() == 0.02)
    }

    @Test
    func endOfEpisodeRemainsArmedAcrossBufferingAndInterruptionTime() async throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 0.02))
        controller.isAudioSessionActive = true
        controller.play()
        #expect(controller.snapshot.state == .buffering)
        controller.setSleepTimer(mode: .endOfEpisode)
        controller.handleAudioSessionInterruptionBegan()

        try await Task.sleep(for: .milliseconds(100))

        #expect(controller.sleepTimerMode == .endOfEpisode)
        #expect(controller.sleepTimerRemaining() == 0.02)
        controller.handleAudioSessionInterruptionEnded(shouldResume: false)
        #expect(controller.sleepTimerMode == .endOfEpisode)
    }

    @Test
    func fixedDurationTimerStillDrainsWhilePaused() async throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 60))
        controller.setSleepTimer(mode: .duration(0.02))
        let revision = controller.playbackIntentRevision

        try await waitUntil { controller.sleepTimerMode == .off }

        #expect(controller.snapshot.state == .paused)
        #expect(controller.playbackIntentRevision > revision)
    }

    @Test
    func restartingSoonAfterSleepTimerExpiresRearmsItsDuration() async throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 60))
        controller.setSleepTimer(mode: .duration(0.02))

        try await waitUntil { controller.sleepTimerMode == .off }
        controller.play()

        #expect(controller.sleepTimerMode == .duration(0.02))
    }

    @Test
    func restartingInsideTheRearmWindowSchedulesFromTheGivenClock() async throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 60))
        controller.setSleepTimer(mode: .duration(0.02))
        try await waitUntil { controller.sleepTimerMode == .off }

        let later = Date.now.addingTimeInterval(4 * 60)
        controller.rearmExpiredSleepTimerIfNeeded(now: later)

        #expect(controller.sleepTimerMode == .duration(0.02))
        #expect(controller.sleepTimerEndsAt == later.addingTimeInterval(0.02))
    }

    @Test
    func restartingAfterTheRearmWindowLeavesTheSleepTimerOff() async throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 60))
        controller.setSleepTimer(mode: .duration(0.02))
        try await waitUntil { controller.sleepTimerMode == .off }

        controller.rearmExpiredSleepTimerIfNeeded(now: .now.addingTimeInterval(5 * 60 + 1))
        #expect(controller.sleepTimerMode == .off)

        controller.play()
        #expect(controller.sleepTimerMode == .off)
        #expect(controller.sleepTimerEndsAt == nil)
    }

    @Test
    func loadingAnotherEpisodeForgetsTheExpiredSleepTimer() async throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(id: "first", duration: 60))
        controller.setSleepTimer(mode: .duration(0.02))
        try await waitUntil { controller.sleepTimerMode == .off }

        try controller.load(episode(id: "second", duration: 60))
        controller.play()

        #expect(controller.sleepTimerMode == .off)
    }

    @Test
    func choosingASleepTimerAfterExpiryReplacesTheRearm() async throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 60))
        controller.setSleepTimer(mode: .duration(0.02))
        try await waitUntil { controller.sleepTimerMode == .off }

        controller.setSleepTimer(mode: .off)
        controller.play()
        #expect(controller.sleepTimerMode == .off)

        controller.setSleepTimer(mode: .duration(0.02))
        try await waitUntil { controller.sleepTimerMode == .off }
        controller.setSleepTimer(mode: .endOfEpisode)
        controller.play()
        #expect(controller.sleepTimerMode == .endOfEpisode)
    }

    @Test
    func naturalEpisodeCompletionPublishesParkedStateBeforeFinishingCallback() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 60))
        var finishedEpisodeID: EpisodeID?
        var callbackPolicy: PlaybackCompletionPolicy?
        var callbackSnapshot: PlaybackSnapshot?
        controller.setEpisodeFinishedHandler { episode, policy in
            finishedEpisodeID = episode.id
            callbackPolicy = policy
            callbackSnapshot = controller.snapshot
        }

        controller.handleCurrentItemDidPlayToEnd()

        #expect(finishedEpisodeID == controller.currentEpisode?.id)
        #expect(callbackPolicy == .advanceIfQueued)
        #expect(callbackSnapshot?.state == .paused)
        #expect(callbackSnapshot?.position == 60)
        #expect(controller.snapshot.state == .paused)
        #expect(controller.snapshot.position == 60)
    }

    @Test
    func endOfEpisodeSleepTimerRequestsStopAfterPublishingParkedState() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 60))
        controller.setSleepTimer(mode: .endOfEpisode)
        var callbackPolicies: [PlaybackCompletionPolicy] = []
        var callbackSnapshot: PlaybackSnapshot?
        controller.setEpisodeFinishedHandler { _, policy in
            callbackPolicies.append(policy)
            callbackSnapshot = controller.snapshot
        }

        controller.handleCurrentItemDidPlayToEnd()

        #expect(callbackPolicies == [.stop])
        #expect(callbackSnapshot?.state == .paused)
        #expect(callbackSnapshot?.position == 60)
        #expect(controller.sleepTimerMode == .off)
        #expect(controller.snapshot.state == .paused)
        #expect(controller.snapshot.position == 60)
    }

    @Test
    func staleItemCompletionIsIgnored() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(id: "current", duration: 60))
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }
        let staleItem = AVPlayerItem(url: URL(string: "https://example.com/stale.mp3")!)

        controller.handleCurrentItemDidPlayToEnd(staleItem)

        #expect(callbackCount == 0)
        #expect(controller.currentEpisode?.id.rawValue == "current")
        #expect(controller.snapshot.position == 0)
        #expect(controller.snapshot.state == .paused)
    }

    @Test
    func playFromSyntheticEpisodeEndRestartsAtZero() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 60), startPosition: 60)

        controller.play()

        #expect(controller.snapshot.position == 0)
        #expect(controller.snapshot.progressBoundaryID > 0)
    }

    @Test
    func replayStartsAtConfiguredIntro() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        let boundaries = PlaybackEpisodeBoundaries(
            skipIntroSeconds: 12,
            skipOutroSeconds: 10
        )
        try controller.load(
            episode(duration: 60),
            startPosition: 60,
            boundaries: boundaries
        )

        controller.play()

        #expect(controller.snapshot.position == 12)
        #expect(controller.snapshot.progressBoundaryID > 0)
    }

    @Test
    func replayAfterOutroFinishUsesLatchWhenDurationGrows() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(
            episode(duration: 100),
            boundaries: PlaybackEpisodeBoundaries(
                skipIntroSeconds: 12,
                skipOutroSeconds: 10
            )
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }

        controller.handleObservedPlaybackPosition(89, duration: 100)
        controller.handleObservedPlaybackPosition(90, duration: 100)
        #expect(controller.isFinishLatchedForTesting)
        let generation = controller.observationGenerationForTesting
        controller.handleObservedDuration(140, observationGeneration: generation)

        controller.play()

        #expect(!controller.isFinishLatchedForTesting)
        #expect(controller.snapshot.position == 12)
        controller.handleObservedPlaybackPosition(12, duration: 140)
        controller.handleObservedPlaybackPosition(20, duration: 140)
        #expect(controller.snapshot.position == 20)
        #expect(callbackCount == 1)
    }

    @Test
    func replayAfterFinishWithoutResolvedDurationClearsLatch() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(
            episode(duration: nil),
            boundaries: PlaybackEpisodeBoundaries(skipIntroSeconds: 15)
        )

        controller.handleCurrentItemDidPlayToEnd()
        #expect(controller.isFinishLatchedForTesting)

        controller.play()

        #expect(!controller.isFinishLatchedForTesting)
        #expect(controller.snapshot.position == 15)
        controller.handleObservedPlaybackPosition(15, duration: nil)
        controller.handleObservedPlaybackPosition(20, duration: nil)
        #expect(controller.snapshot.position == 20)
    }

    @Test
    func oldLoadPositionAndDurationCallbacksCannotMutateReplacement() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(id: "first", duration: 60))
        let oldGeneration = controller.observationGenerationForTesting
        try controller.load(
            episode(id: "second", duration: 120),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }
        let originalSnapshot = controller.snapshot

        controller.handleObservedPlaybackPosition(
            110,
            duration: 120,
            observationGeneration: oldGeneration
        )
        controller.handleObservedDuration(
            999,
            observationGeneration: oldGeneration
        )

        #expect(controller.snapshot == originalSnapshot)
        #expect(controller.currentEpisode?.id.rawValue == "second")
        #expect(callbackCount == 0)
        #expect(!controller.isFinishLatchedForTesting)
    }

    @Test
    func crossingOutroCompletesAtFullDurationAndParksPaused() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(
            episode(duration: 100),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        var callbackPolicies: [PlaybackCompletionPolicy] = []
        controller.setEpisodeFinishedHandler { _, policy in callbackPolicies.append(policy) }

        controller.handleObservedPlaybackPosition(89.99, duration: 100)
        #expect(callbackPolicies.isEmpty)
        controller.handleObservedPlaybackPosition(90, duration: 100)

        #expect(callbackPolicies == [.advanceIfQueued])
        #expect(controller.snapshot.state == .paused)
        #expect(controller.snapshot.position == 100)
    }

    @Test
    func preciseBoundaryCallbackCompletesAtConfiguredCutoff() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(
            episode(duration: 100),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }
        let generation = controller.observationGenerationForTesting
        #expect(controller.outroBoundaryCutoffForTesting == 90)
        controller.handleObservedPlaybackPosition(89.75, duration: 100)

        controller.handleOutroBoundaryReached(90, observationGeneration: generation)

        #expect(callbackCount == 1)
        #expect(controller.snapshot.state == .paused)
        #expect(controller.snapshot.position == 100)
    }

    @Test(
        "A zone's start reached in playback skips to its end once, from the time the player reads",
        arguments: zip([30.004, 29.99], ["30.004", "29.990"])
    )
    func zoneStartBoundarySkipsOnce(playerTime: TimeInterval, from: String) throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        var events: [String] = []
        controller.setEventLogHandler { events.append($0) }
        try controller.load(episode(duration: 100))
        let zone = PlaybackSkipZone(id: 1, startTime: 30, endTime: 40)
        controller.setSkipZones([zone])
        controller.handleObservedPlaybackPosition(29.6, duration: 100)

        controller.handleSkipZoneBoundaryReached(zone, playerTime: playerTime)
        controller.handleObservedPlaybackPosition(39.97, duration: 100)

        #expect(controller.lastAutoSkipEvent == PlaybackAutoSkipEvent(zoneID: 1, sequence: 1))
        #expect(events.filter { $0.contains("auto-skip zone=") }.count == 1)
        #expect(events.contains { $0.hasSuffix("auto-skip zone=1 from=\(from) to=40.000") })
    }

    @Test("A zone's start reached while a scrub is pending neither skips nor ends the scrub's protection")
    func zoneStartBoundaryDuringScrubLeavesIt() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(episode(duration: 100))
        let zones = [
            PlaybackSkipZone(id: 1, startTime: 10, endTime: 20),
            PlaybackSkipZone(id: 2, startTime: 20.5, endTime: 30)
        ]
        controller.setSkipZones(zones)
        controller.handleObservedPlaybackPosition(20.4, duration: 100)
        controller.seek(to: 19.9)

        controller.handleSkipZoneBoundaryReached(zones[1], playerTime: 20.5)
        controller.handleObservedPlaybackPosition(22.5, duration: 100)

        #expect(controller.lastAutoSkipEvent == nil)
        #expect(controller.snapshot.position == 19.9)
    }

    @Test("A reading sampled before a short scrub into a zone and handled after it does not let the landing skip the zone")
    func staleReadingBeforeScrubIntoZoneDoesNotSkip() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(episode(duration: 100))
        controller.setSkipZones([PlaybackSkipZone(id: 1, startTime: 20, endTime: 30)])
        controller.handleObservedPlaybackPosition(19.0, duration: 100)

        controller.seek(to: 20.5)
        controller.handleObservedPlaybackPosition(19.0, duration: 100)
        controller.handleObservedPlaybackPosition(20.5, duration: 100)

        #expect(controller.lastAutoSkipEvent == nil)
    }

    @Test("A zone's start reached after its skip, with the player a hair inside the zone, does not skip again")
    func lateZoneStartBoundaryAfterSkipDoesNotSkipAgain() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(episode(duration: 100))
        let zone = PlaybackSkipZone(id: 1, startTime: 10, endTime: 20)
        controller.setSkipZones([zone])
        controller.handleObservedPlaybackPosition(9.6, duration: 100)
        controller.handleObservedPlaybackPosition(10.6, duration: 100)
        controller.handleObservedPlaybackPosition(20, duration: 100)

        controller.handleSkipZoneBoundaryReached(zone, playerTime: 19.97)

        #expect(controller.lastAutoSkipEvent == PlaybackAutoSkipEvent(zoneID: 1, sequence: 1))
    }

    @Test("A playback settings load straight after an automatic skip does not let a landing a hair short skip the zone again")
    func settingsLoadAfterSkipDoesNotSkipAgain() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(episode(duration: 100))
        controller.setSkipZones([PlaybackSkipZone(id: 1, startTime: 10, endTime: 20)])
        controller.handleObservedPlaybackPosition(9.6, duration: 100)
        controller.handleObservedPlaybackPosition(10.6, duration: 100)

        controller.setAutoSkipEnabled(true)
        controller.handleObservedPlaybackPosition(19.97, duration: 100)

        #expect(controller.lastAutoSkipEvent == PlaybackAutoSkipEvent(zoneID: 1, sequence: 1))
    }

    @Test("A zone's start handled after Auto-Skip is switched off does not finish the episode at the outro cutoff")
    func zoneStartBoundaryAfterAutoSkipOffDoesNotFinish() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(
            episode(duration: 100),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }
        let zone = PlaybackSkipZone(id: 1, startTime: 89.8, endTime: 95)
        controller.setSkipZones([zone])
        controller.handleObservedPlaybackPosition(89, duration: 100)
        controller.setAutoSkipEnabled(false)

        controller.handleSkipZoneBoundaryReached(zone, playerTime: 90.01)

        #expect(callbackCount == 0)
        #expect(controller.snapshot.position == 89)
    }

    @Test("A zone's start handled with the player already in a later zone leaves the first zone to the tick")
    func zoneStartBoundaryInLaterZoneLeavesItToTheTick() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(episode(duration: 100))
        let zones = [
            PlaybackSkipZone(id: 1, startTime: 10.5, endTime: 11.5),
            PlaybackSkipZone(id: 2, startTime: 12.6, endTime: 20)
        ]
        controller.setSkipZones(zones)
        controller.handleObservedPlaybackPosition(10, duration: 100)

        controller.handleSkipZoneBoundaryReached(zones[0], playerTime: 12.7)
        controller.handleObservedPlaybackPosition(11, duration: 100)

        #expect(controller.lastAutoSkipEvent == PlaybackAutoSkipEvent(zoneID: 1, sequence: 1))
    }

    @Test("A zone's start read a hair before the outro cutoff, with playback published past it, skips without finishing")
    func zoneStartBoundaryReadBeforeCutoffSkipsWithoutFinishing() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(
            episode(duration: nil),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }
        let zone = PlaybackSkipZone(id: 7, startTime: 90.03, endTime: 95)
        controller.setSkipZones([zone])
        controller.handleObservedPlaybackPosition(90.01, duration: nil)
        controller.handleObservedDuration(100, observationGeneration: controller.observationGenerationForTesting)

        controller.handleSkipZoneBoundaryReached(zone, playerTime: 89.99)

        #expect(callbackCount == 0)
        #expect(controller.lastAutoSkipEvent == PlaybackAutoSkipEvent(zoneID: 7, sequence: 1))
        #expect(controller.snapshot.position == 95)
    }

    @Test("The same zones handed over again leave the listener in a zone they scrubbed into")
    func sameZonesAgainLeaveAScrubbedZone() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(episode(duration: 100))
        let zones = [
            PlaybackSkipZone(id: 1, startTime: 10, endTime: 15),
            PlaybackSkipZone(id: 2, startTime: 15, endTime: 20)
        ]
        controller.setSkipZones(zones)
        controller.seek(to: 12)

        controller.setSkipZones(zones)

        #expect(controller.lastAutoSkipEvent == nil)
        #expect(controller.snapshot.position == 12)
    }

    @Test("A skip made on the download before its item reports a longer duration ends at the zone's end once it does")
    func skipBeforeDownloadDurationReachesZoneEnd() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        let current = episode(duration: 20)
        try controller.load(current)
        try #require(controller.useDownloadedAudio(at: URL(filePath: "/tmp/opencast-longer-download.m4a"), for: current.id))
        controller.setSkipZones([PlaybackSkipZone(id: 1, startTime: 10, endTime: 30)])
        controller.handleObservedPlaybackPosition(9.6, duration: nil)
        controller.handleObservedPlaybackPosition(10.6, duration: nil)

        controller.handleObservedDuration(40, observationGeneration: controller.observationGenerationForTesting)

        #expect(controller.snapshot.position == 30)
    }

    @Test
    func resolvingUnknownDurationInstallsPreciseBoundary() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(
            episode(duration: nil),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        let generation = controller.observationGenerationForTesting
        #expect(controller.outroBoundaryCutoffForTesting == nil)

        controller.handleObservedDuration(100, observationGeneration: generation)

        #expect(controller.outroBoundaryCutoffForTesting == 90)
    }

    @Test
    func outroCompletionCallsFinishedHandlerOnlyOnce() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(
            episode(duration: 100),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }

        controller.handleObservedPlaybackPosition(89, duration: 100)
        controller.handleObservedPlaybackPosition(90, duration: 100)
        controller.handleObservedPlaybackPosition(91, duration: 100)
        controller.handleCurrentItemDidPlayToEnd()

        #expect(callbackCount == 1)
        #expect(controller.snapshot.position == 100)
    }

    @Test
    func autoSkipAcrossOutroCompletesInsteadOfLandingPastCutoff() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(
            episode(duration: 100),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        controller.setSkipZones([
            PlaybackSkipZone(id: 7, startTime: 80, endTime: 95)
        ])
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }

        controller.handleObservedPlaybackPosition(79, duration: 100)
        controller.handleObservedPlaybackPosition(80, duration: 100)

        #expect(callbackCount == 1)
        #expect(controller.snapshot.state == .paused)
        #expect(controller.snapshot.position == 100)
        #expect(controller.lastAutoSkipEvent == PlaybackAutoSkipEvent(zoneID: 7, sequence: 1))
    }

    @Test
    func manualSeeksIntoTrimmedRegionsRemainExactAndDoNotCompleteOutro() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer { AVFoundationPlaybackTestGate.release() }
        let fixtureURL = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a", settings: VoiceBoostAudioFixture.aacSettings(), duration: 20
        )
        var current = episode(duration: 20)
        current.audioURL = fixtureURL
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
            try? FileManager.default.removeItem(at: fixtureURL)
        }
        try controller.load(
            current,
            boundaries: PlaybackEpisodeBoundaries(
                skipIntroSeconds: 4,
                skipOutroSeconds: 5
            )
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }
        var events: [String] = []
        controller.setEventLogHandler { events.append($0) }

        controller.seek(to: 2)
        #expect(controller.snapshot.position == 2)

        controller.seek(to: 17)
        try await waitUntil { events.contains { $0.contains("seek completed target=17") } }
        controller.handleObservedPlaybackPosition(18, duration: 20)

        #expect(controller.snapshot.position == 18)
        #expect(callbackCount == 0)
    }

    @Test("A reading sampled before a short seek back across the outro cutoff and handled after it does not finish the episode")
    func staleReadingAfterSeekBackAcrossOutroDoesNotFinish() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(
            episode(duration: 100),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }
        controller.seek(to: 95)
        controller.handleObservedPlaybackPosition(95.4, duration: 100)

        controller.seek(to: 89)
        controller.handleObservedPlaybackPosition(91.0, duration: 100)

        #expect(callbackCount == 0)
    }

    @Test("The outro cutoff reached while a seek back below it is pending does not finish the episode")
    func outroBoundaryDuringSeekBackDoesNotFinish() throws {
        let controller = AVFoundationPlaybackController()
        defer { controller.unload() }
        try controller.load(
            episode(duration: 100),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }
        controller.handleObservedPlaybackPosition(89.75, duration: 100)

        controller.seek(to: 88)
        controller.handleOutroBoundaryReached(90, observationGeneration: controller.observationGenerationForTesting)

        #expect(callbackCount == 0)
    }

    @Test
    func endOfEpisodeSleepTimerUsesOutroCutoffAndRequestsStop() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(
            episode(duration: 100),
            startPosition: 20,
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        controller.setSleepTimer(mode: .endOfEpisode)
        var callbackPolicies: [PlaybackCompletionPolicy] = []
        controller.setEpisodeFinishedHandler { _, policy in callbackPolicies.append(policy) }

        #expect(controller.sleepTimerRemaining() == 70)
        controller.handleObservedPlaybackPosition(20, duration: 100)
        controller.handleObservedPlaybackPosition(89, duration: 100)
        controller.handleObservedPlaybackPosition(90, duration: 100)

        #expect(controller.sleepTimerMode == .off)
        #expect(controller.snapshot.position == 100)
        #expect(callbackPolicies == [.stop])
    }

    @Test
    func unknownDurationActivatesOutroWhenDurationResolves() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(
            episode(duration: nil),
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }

        controller.handleObservedPlaybackPosition(89, duration: nil)
        #expect(callbackCount == 0)
        controller.handleObservedPlaybackPosition(90, duration: 100)

        #expect(callbackCount == 1)
        #expect(controller.snapshot.position == 100)
    }

    @Test
    func trimsAreIgnoredWhenTheyLeaveNoPlayableSpan() throws {
        let boundaries = PlaybackEpisodeBoundaries(
            skipIntroSeconds: 15,
            skipOutroSeconds: 5
        )
        #expect(boundaries.ordinaryStartPosition(0, duration: 20) == 0)
        #expect(boundaries.replayPosition(duration: 20) == 0)
        #expect(boundaries.outroCutoff(duration: 20) == nil)

        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 20), boundaries: boundaries)
        var callbackCount = 0
        controller.setEpisodeFinishedHandler { _, _ in callbackCount += 1 }

        controller.handleObservedPlaybackPosition(14, duration: 20)
        controller.handleObservedPlaybackPosition(15, duration: 20)

        #expect(callbackCount == 0)
        #expect(controller.snapshot.position == 15)
    }

    @Test
    func nextTrackAdvancesQueueOnlyWhenQueueIsNonempty() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(duration: 120), startPosition: 30)
        var advanceCount = 0
        controller.setNextTrackHandler { advanceCount += 1 }

        controller.handleNextTrackCommand()
        #expect(controller.snapshot.position == 45)
        #expect(advanceCount == 0)

        controller.setHasQueuedNextEpisode(true)
        controller.handleNextTrackCommand()
        #expect(controller.snapshot.position == 45)
        #expect(advanceCount == 1)

        controller.setHasQueuedNextEpisode(false)
        controller.handleNextTrackCommand()
        #expect(controller.snapshot.position == 60)
        #expect(advanceCount == 1)
    }

    @Test
    func remoteRateChangeUsesInstalledPersistenceHandler() {
        let controller = AVFoundationPlaybackController()
        var requestedRate: Float?
        controller.setRemotePlaybackRateChangeHandler { requestedRate = $0 }

        controller.handleRemotePlaybackRateChange(1.5)

        #expect(requestedRate == 1.5)
        #expect(controller.snapshot.rate == 1)
    }

    @Test
    func switchingEpisodesCancelsEndOfEpisodeSleepTimer() throws {
        let controller = AVFoundationPlaybackController()
        defer {
            controller.unload()
        }
        try controller.load(episode(id: "first", duration: 600))
        controller.setSleepTimer(mode: .endOfEpisode)
        #expect(controller.sleepTimerMode == .endOfEpisode)

        try controller.load(episode(id: "second", duration: 300))

        #expect(controller.sleepTimerMode == .off)
        #expect(controller.sleepTimerEndsAt == nil)
    }

    private func waitForTerminalPlaybackState(
        in controller: AVFoundationPlaybackController
    ) async throws -> PlaybackState {
        let deadline = Date.now.addingTimeInterval(60)
        while Date.now < deadline {
            if case .failed = controller.snapshot.state {
                return controller.snapshot.state
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return controller.snapshot.state
    }

    private func waitForPlaybackState(
        in controller: AVFoundationPlaybackController,
        matching predicate: (PlaybackState) -> Bool
    ) async throws -> PlaybackState {
        let deadline = Date.now.addingTimeInterval(60)
        while Date.now < deadline {
            let state = controller.snapshot.state
            if predicate(state) {
                return state
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return controller.snapshot.state
    }

    private func waitForActivationCalls(
        _ expectedCount: Int,
        probe: AudioSessionActivationProbe
    ) async throws {
        try await waitUntil {
            await probe.recordedCallCount() >= expectedCount
        }
    }

    private func waitUntil(
        _ predicate: () async -> Bool
    ) async throws {
        let deadline = Date.now.addingTimeInterval(60)
        while Date.now < deadline {
            if await predicate() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for playback test condition.")
    }

    private func playbackEpisode(audioURL: URL) -> Episode {
        Episode(
            id: EpisodeID(rawValue: "activation-fixture"),
            podcastID: PodcastID(rawValue: "podcast"),
            podcastTitle: "Podcast",
            title: "Activation Fixture",
            duration: 4,
            audioURL: audioURL
        )
    }
}
