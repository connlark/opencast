import Foundation
@preconcurrency import MediaPlayer
import OpenCastCore
import OpenCastVoiceBoost
import Testing
@testable import OpenCastPlayback

@MainActor
struct AVFoundationPlaybackControllerPauseShorteningTests {
    @available(macOS 27, *)
    @Test("Pauses are shortened only in a downloaded episode, and only with the setting on", arguments: [
        (isEnabled: true, isDownloaded: true, isShortened: true),
        (isEnabled: true, isDownloaded: false, isShortened: false),
        (isEnabled: false, isDownloaded: true, isShortened: false)
    ])
    func choosesTheTransport(isEnabled: Bool, isDownloaded: Bool, isShortened: Bool) async throws {
        try await withController(PauseShorteningFixture.pauses(2)) { controller, downloaded in
            controller.setPauseShorteningEnabled(isEnabled)
            let current = isDownloaded ? downloaded : episode(duration: 240)
            try controller.load(current)

            #expect(isShortening(controller) == isShortened)
            #expect(controller.currentItemSourceIdentity?.assetURL == current.audioURL)
        }
    }

    @available(macOS 27, *)
    @Test("The episode plays to its end, parks at the file's duration and lets the next one start")
    func playsToTheEnd() async throws {
        try await withController(PauseShorteningFixture.pauses(2)) { controller, downloaded in
            var policies: [PlaybackCompletionPolicy] = []
            controller.setEpisodeFinishedHandler { policies.append($1) }
            try controller.load(downloaded)
            controller.setRate(3)
            controller.play()
            try await waitUntil { !policies.isEmpty }

            #expect(policies == [.advanceIfQueued])
            #expect(controller.state == .paused)
            #expect(controller.position == 5)
            #expect(controller.currentItemSourceIdentity == PlaybackItemSourceIdentity(
                assetURL: try #require(downloaded.audioURL), kind: .localFile, itemDuration: 5
            ))
        }
    }

    @available(macOS 27, *)
    @Test("Loading another episode stops the one that was playing")
    func loadingAnotherEpisodeStopsTheEngine() async throws {
        let diagnostics = VoiceBoostAudioTapDiagnostics()
        try await withController([.tone(seconds: 60)], diagnostics: diagnostics) { controller, downloaded in
            controller.setVoiceBoostEnabled(true)
            try controller.load(downloaded)
            controller.setRate(3)
            controller.play()
            try await waitUntil { controller.position > 1 }

            try controller.load(episode(id: "stream", duration: 240))
            let framesAtLoad = diagnostics.snapshot.processedFrameCount
            try await Task.sleep(for: .seconds(1))

            #expect(diagnostics.snapshot.processedFrameCount - framesAtLoad < 44_100)
            #expect(controller.currentEpisode?.id.rawValue == "stream")
            #expect(controller.position == 0)
        }
    }

    @available(macOS 27, *)
    @Test("Playback goes on where it stopped, on the same item", arguments: [false, true])
    func resumesOnTheSameItem(afterInterruption: Bool) async throws {
        try await withController(PauseShorteningFixture.pauses(5)) { controller, downloaded in
            try controller.load(downloaded)
            controller.play()
            try await waitUntil { controller.position >= 1 }
            let generation = controller.currentItemGeneration

            if afterInterruption {
                // The engine and the system can each report it.
                controller.handleAudioSessionInterruptionBegan()
                controller.handleAudioSessionInterruptionBegan()
            } else {
                controller.pause()
            }
            #expect(controller.state == .paused)
            let pausedPosition = controller.position
            if afterInterruption {
                controller.handleAudioSessionInterruptionEnded(shouldResume: true)
            } else {
                controller.play()
            }
            try await waitUntil { controller.state == .playing && controller.position > pausedPosition }

            #expect(controller.currentItemGeneration == generation)
            #expect(isShortening(controller))
        }
    }

    @available(macOS 27, *)
    @Test("A speed change while playing is heard at once")
    func speedChangeWhilePlaying() async throws {
        try await withController([.tone(seconds: 60)]) { controller, downloaded in
            try controller.load(downloaded)
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { clock.lastPlayingPosition > 0.2 }
            controller.setRate(3)
            let start = (position: clock.lastPlayingPosition, at: ContinuousClock.now)
            try await waitUntil { clock.lastPlayingPosition > start.position + 6 }

            #expect(ContinuousClock.now - start.at < .seconds(5))
        }
    }

    @available(macOS 27, *)
    @Test("Pausing and skipping start from the position that was heard, not the last tick's", arguments: [
        (skips: false, lands: 2.0..<2.8),
        (skips: true, lands: 7.0..<7.8)
    ])
    func usesTheLivePosition(skips: Bool, lands: Range<TimeInterval>) async throws {
        try await withController(PauseShorteningFixture.pauses(5)) { controller, downloaded in
            try controller.load(downloaded)
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            // The tick at 1 comes before the first removed pause and the next one is at 2.8.
            try await waitUntil { clock.lastPlayingPosition > 2 }
            let boundary = controller.progressBoundaryID
            if skips {
                controller.skip(by: 5)
            } else {
                controller.pause()
            }

            #expect(lands.contains(controller.position))
            #expect(controller.progressBoundaryID > boundary)
        }
    }

    @available(macOS 27, *)
    @Test("Turning the setting on and off mid-episode keeps the session and the learned loudness")
    func togglingKeepsTheSession() async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer { AVFoundationPlaybackTestGate.release() }
        let url = try PauseShorteningFixture.writeWave([.tone(seconds: 60)])
        defer { try? FileManager.default.removeItem(at: url) }
        var taps: [VoiceBoostAudioTap] = []
        let controller = AVFoundationPlaybackController(
            voiceBoostTapDiagnostics: nil,
            voiceBoostAudioTapFactory: { configuration, diagnostics in
                let tap = try VoiceBoostAudioTap(configuration: configuration, diagnostics: diagnostics)
                taps.append(tap)
                return tap
            }
        )
        defer { controller.unload() }
        controller.setPlaybackDiagnosticsEnabled(true)
        var current = episode(duration: 60)
        current.audioURL = url
        try controller.load(current, startPosition: 2)
        controller.setRate(2)
        controller.setSleepTimer(mode: .endOfEpisode)
        let clock = MediaClockLog(controller)
        defer { clock.stop() }
        controller.play()
        // More than either side of the switch hears in this test, so only carried history reaches it.
        try await waitUntil { (taps.last?.captureContinuationState()?.integratedBlockCount ?? 0) >= 60 }

        for isEnabled in [true, false] {
            try await waitUntil { clock.lastPlayingPosition > controller.position + 0.7 }
            let heard = clock.lastPlayingPosition
            controller.setPauseShorteningEnabled(isEnabled)

            #expect(isShortening(controller) == isEnabled)
            #expect(abs(controller.position - heard) < 0.6)
            #expect(controller.rate == 2)
            #expect(controller.sleepTimerMode == .endOfEpisode)
            try await waitUntil { controller.state == .playing && clock.lastPlayingPosition > heard + 0.5 }
        }
        #expect((taps.last?.captureContinuationState()?.integratedBlockCount ?? 0) > 60)

        let generation = controller.currentItemGeneration
        controller.setPauseShorteningEnabled(false)
        #expect(controller.currentItemGeneration == generation)
    }

    @available(macOS 27, *)
    @Test("A stream moves to shortened pauses when its download completes, from the position that was heard")
    func downloadedAudioIsShortened() async throws {
        try await withController([.tone(seconds: 30)]) { controller, downloaded in
            let fileURL = try #require(downloaded.audioURL)
            let server = try HTTPFixtureServer(
                data: Data(contentsOf: fileURL), fileName: "stream.wav", contentType: "audio/wav"
            )
            defer { server.stop() }
            var stream = downloaded
            stream.audioURL = server.url
            try controller.load(stream)
            let generation = controller.currentItemGeneration
            controller.setPauseShorteningEnabled(false)
            controller.setPauseShorteningEnabled(true)
            #expect(controller.currentItemGeneration == generation)
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { controller.position >= 1 && clock.lastPlayingPosition > controller.position + 0.6 }
            #expect(!isShortening(controller))
            let heard = clock.lastPlayingPosition
            let samplesBefore = clock.samples.count

            #expect(controller.useDownloadedAudio(at: fileURL, for: stream.id))

            #expect(isShortening(controller))
            #expect((heard..<(heard + 1)).contains(controller.position))
            try await waitUntil { clock.lastPlayingPosition > heard + 1 }
            #expect(isShortening(controller))
            #expect(!clock.samples.dropFirst(samplesBefore).contains { $0.position < heard })
        }
    }

    @available(macOS 27, *)
    @Test("Changing the setting after the playing download was deleted leaves it playing", arguments: [true, false])
    func togglingAfterTheDownloadWasDeleted(isEnabled: Bool) async throws {
        try await withController([.tone(seconds: 30)]) { controller, downloaded in
            controller.setPauseShorteningEnabled(!isEnabled)
            try controller.load(downloaded)
            controller.play()
            try await waitUntil { controller.position >= 1 }
            try FileManager.default.removeItem(at: try #require(downloaded.audioURL))

            controller.setPauseShorteningEnabled(isEnabled)
            try await waitUntil { controller.state != .playing || controller.position > 3 }

            #expect(controller.state == .playing)
            try controller.load(downloaded)
            #expect(isShortening(controller) == isEnabled)
        }
    }

    @available(macOS 27, *)
    @Test("A file the engine gives up on plays on from there, and the next load tries the engine again")
    func fallsBackWhenTheEngineFails() async throws {
        try await withController(PauseShorteningFixture.writeAACDamagedInTheMiddle()) { controller, downloaded in
            try controller.load(downloaded)
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { controller.state == .playing }
            #expect(isShortening(controller))
            try await waitUntil { !isShortening(controller) }

            #expect(abs(controller.position - clock.lastPlayingPosition) < 0.3)
            let fallbackPosition = controller.position
            try await waitUntil { controller.state == .playing && controller.position > fallbackPosition + 0.5 }

            try controller.load(downloaded)
            #expect(isShortening(controller))
        }
    }

    @available(macOS 27, *)
    @Test("An ad that starts inside a removed pause is skipped there, once")
    func skipsAnAdStartingInsideARemovedPause() async throws {
        try await withController(PauseShorteningFixture.pauses(5)) { controller, downloaded in
            var events: [String] = []
            controller.setEventLogHandler { events.append($0) }
            try controller.load(downloaded)
            // The pause from 1 to 2 is heard until about 1.1 and goes on at 1.9.
            controller.setSkipZones([PlaybackSkipZone(id: 1, startTime: 1.5, endTime: 6.5)])
            controller.play()
            try await waitUntil { controller.position > 8 }

            let skips = events.filter { $0.contains("auto-skip zone=1") }
            #expect(skips.count == 1)
            #expect(skips.first?.contains(/from=1\.[567]/) == true, "the tick at 2.8 made the skip")
            #expect(controller.lastAutoSkipEvent?.sequence == 1)
        }
    }

    @available(macOS 27, *)
    @Test("A second ad that a removed pause brings close to the first is skipped too")
    func skipsASecondAdAfterARemovedPause() async throws {
        try await withController([
            .tone(seconds: 2), .silence(seconds: 2), .tone(seconds: 3), .silence(seconds: 2), .tone(seconds: 6)
        ]) { controller, downloaded in
            var events: [String] = []
            controller.setEventLogHandler { events.append($0) }
            try controller.load(downloaded)
            controller.setSkipZones([
                PlaybackSkipZone(id: 1, startTime: 0.5, endTime: 2),
                PlaybackSkipZone(id: 2, startTime: 4, endTime: 7)
            ])
            controller.play()
            try await waitUntil { controller.position > 7 }

            // The first tick after the landing reads 9.6. Taken for a stale one, it would hold the position at 7.
            #expect(controller.position < 10)
            #expect(controller.lastAutoSkipEvent == PlaybackAutoSkipEvent(zoneID: 2, sequence: 2))
            // Without its boundary the second ad would wait for the tick at 4.6.
            #expect(events.contains { $0.contains(/auto-skip zone=2 from=4\.[012]\d* to=7/) })
        }
    }

    @available(macOS 27, *)
    @Test("An ad found or switched on between two ticks is judged by what was heard since the last one", arguments: [
        (isFoundLate: true, ad: PlaybackSkipZone(id: 1, startTime: 1.2, endTime: 8), skips: true),
        (isFoundLate: false, ad: PlaybackSkipZone(id: 1, startTime: 0.5, endTime: 1.3), skips: false)
    ])
    func judgesALateAdAtTheLivePosition(isFoundLate: Bool, ad: PlaybackSkipZone, skips: Bool) async throws {
        try await withController([.tone(seconds: 10)]) { controller, downloaded in
            try controller.load(downloaded)
            if !isFoundLate {
                controller.setAutoSkipEnabled(false)
                controller.setSkipZones([ad])
            }
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { clock.lastPlayingPosition > 1.5 }
            if isFoundLate {
                controller.setSkipZones([ad])
            } else {
                controller.setAutoSkipEnabled(true)
            }

            #expect((controller.lastAutoSkipEvent != nil) == skips)
        }
    }

    @available(macOS 27, *)
    @Test("An ad that runs to the end of the episode finishes it")
    func adAtTheEndFinishesTheEpisode() async throws {
        try await withController(PauseShorteningFixture.pauses(5)) { controller, downloaded in
            var isFinished = false
            controller.setEpisodeFinishedHandler { _, _ in isFinished = true }
            try controller.load(downloaded)
            controller.setSkipZones([PlaybackSkipZone(id: 1, startTime: 0.5, endTime: 11)])
            controller.play()
            try await waitUntil { isFinished }

            #expect(controller.lastAutoSkipEvent?.zoneID == 1)
            #expect(controller.position == 11)
            #expect(controller.state == .paused)
        }
    }

    @available(macOS 27, *)
    @Test("Skip Outro ends the episode at its cutoff")
    func outroCutoffEndsTheEpisode() async throws {
        try await withController(PauseShorteningFixture.pauses(5)) { controller, downloaded in
            var isFinished = false
            controller.setEpisodeFinishedHandler { _, _ in isFinished = true }
            try controller.load(downloaded, boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 8))
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { isFinished }

            #expect(controller.position == 11)
            // Without its boundary the cutoff at 3 would wait for the tick at 4.6.
            #expect(clock.lastPlayingPosition < 3.5)
        }
    }

    @available(macOS 27, *)
    @Test("An outro reached just before the listener pauses does not start the next episode", arguments: [
        (skipOutroSeconds: 8, ads: []),
        (skipOutroSeconds: 5, ads: [PlaybackSkipZone(id: 1, startTime: 2, endTime: 9)])
    ])
    func outroReachedBeforeAPauseStops(skipOutroSeconds: TimeInterval, ads: [PlaybackSkipZone]) async throws {
        try await withController([.tone(seconds: 10)]) { controller, downloaded in
            var policies: [PlaybackCompletionPolicy] = []
            controller.setEpisodeFinishedHandler { policies.append($1) }
            try controller.load(downloaded, boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: skipOutroSeconds))
            controller.setSkipZones(ads)
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { clock.lastPlayingPosition > 1 }
            // The crossing at 2 is reported only after the pause.
            try holdMainActor { controller.positionToSave > 2.05 }
            controller.pause()
            #expect(policies.isEmpty)
            try await waitUntil { !policies.isEmpty }

            #expect(policies == [.stop])
        }
    }

    @available(macOS 27, *)
    @Test("An outro reached just before an ad is found or switched on ends the episode there", arguments: [true, false])
    func outroReachedBeforeALateAd(isFoundLate: Bool) async throws {
        try await withController([.tone(seconds: 10)]) { controller, downloaded in
            let ad = PlaybackSkipZone(id: 1, startTime: 1.2, endTime: 4)
            var isFinished = false
            controller.setEpisodeFinishedHandler { _, _ in isFinished = true }
            try controller.load(downloaded, boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 8))
            if !isFoundLate {
                controller.setAutoSkipEnabled(false)
                controller.setSkipZones([ad])
            }
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { clock.lastPlayingPosition > 1 }
            try holdMainActor { controller.positionToSave > 2.05 }
            if isFoundLate {
                controller.setSkipZones([ad])
            } else {
                controller.setAutoSkipEnabled(true)
            }

            #expect(isFinished)
            #expect(controller.lastAutoSkipEvent == nil)
        }
    }

    @available(macOS 27, *)
    @Test("An outro reached just before the download replaces the stream starts the next episode, on its own audio")
    func outroReachedBeforeTheDownloadSwap() async throws {
        try await withController([.tone(seconds: 30)]) { controller, downloaded in
            let fileURL = try #require(downloaded.audioURL)
            let server = try HTTPFixtureServer(
                data: Data(contentsOf: fileURL), fileName: "stream.wav", contentType: "audio/wav"
            )
            defer { server.stop() }
            var stream = downloaded
            stream.audioURL = server.url
            let next = episode(id: "next", duration: 240)
            controller.setEpisodeFinishedHandler { _, _ in try? controller.load(next) }
            try controller.load(stream, boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 28))
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { clock.lastPlayingPosition > 1.5 }
            let start = ContinuousClock.now
            try holdMainActor { ContinuousClock.now - start > .seconds(1) }

            #expect(!controller.useDownloadedAudio(at: fileURL, for: stream.id))
            #expect(controller.currentEpisode?.id == next.id)
            #expect(controller.currentItemSourceIdentity?.assetURL == next.audioURL)
        }
    }

    @available(macOS 27, *)
    @Test("Applying the Auto-Skip setting again leaves an ad just reached to its own report")
    func reapplyingAutoSkipFinishesNothing() async throws {
        try await withController([.tone(seconds: 10)]) { controller, downloaded in
            var isFinished = false
            controller.setEpisodeFinishedHandler { _, _ in isFinished = true }
            try controller.load(downloaded, boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 5))
            controller.setSkipZones([PlaybackSkipZone(id: 1, startTime: 2, endTime: 9)])
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { clock.lastPlayingPosition > 1 }
            try holdMainActor { controller.positionToSave > 2.05 }
            controller.setAutoSkipEnabled(true)

            #expect(!isFinished)
            try await waitUntil { isFinished }
            #expect(controller.lastAutoSkipEvent?.zoneID == 1)
        }
    }

    @available(macOS 27, *)
    @Test("Unloading an episode whose outro was just reached does not start the next one")
    func unloadingAtTheOutroFinishesNothing() async throws {
        try await withController([.tone(seconds: 10)]) { controller, downloaded in
            var isFinished = false
            controller.setEpisodeFinishedHandler { _, _ in isFinished = true }
            try controller.load(downloaded, boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 8))
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { clock.lastPlayingPosition > 1 }
            try holdMainActor { controller.positionToSave > 2.05 }
            controller.unload()

            #expect(!isFinished)
        }
    }

    @available(macOS 27, *)
    @Test("A media clock client follows the episode's clock across the switch and a removed pause")
    func mediaClockFollowsTheEngine() async throws {
        try await withController(PauseShorteningFixture.pauses(2)) { controller, downloaded in
            controller.setPauseShorteningEnabled(false)
            try controller.load(downloaded)
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.setPauseShorteningEnabled(true)
            controller.play()
            try await waitUntil { clock.lastPlayingPosition > 2.5 }
            controller.pause()
            try await waitUntil { clock.samples.last?.isPlaying == false }

            #expect(clock.samples.contains { $0.isPlaying && (0.2..<1).contains($0.position) })
            #expect(!clock.samples.contains { (1.2..<1.9).contains($0.position) })
        }
    }

    @available(macOS 27, *)
    @Test("A media services reset goes on from the position that was heard")
    func mediaServicesResetGoesOn() async throws {
        try await withController(PauseShorteningFixture.pauses(5)) { controller, downloaded in
            try controller.load(downloaded)
            let clock = MediaClockLog(controller)
            defer { clock.stop() }
            controller.play()
            try await waitUntil { clock.lastPlayingPosition > 2 }
            let generation = controller.currentItemGeneration

            controller.handleAudioSessionMediaServicesWereReset()

            #expect(controller.currentItemGeneration > generation)
            #expect((2..<2.8).contains(controller.position))
            try await waitUntil { controller.state == .playing && controller.position > 4 }
            #expect(isShortening(controller))
        }
    }

    @available(macOS 27, *)
    @Test("Voice Boost turned on while pauses are shortened reaches the audio")
    func voiceBoostReachesTheEngine() async throws {
        let diagnostics = VoiceBoostAudioTapDiagnostics()
        try await withController([.tone(seconds: 20)], diagnostics: diagnostics) { controller, downloaded in
            try controller.load(downloaded)
            controller.play()
            try await waitUntil { controller.state == .playing }
            #expect(diagnostics.snapshot.processedFrameCount == 0)

            controller.setVoiceBoostEnabled(true)
            try await waitUntil { diagnostics.snapshot.processedFrameCount > 44_100 }
        }
    }

    @available(macOS 27, *)
    @Test("The lock screen is told the position again as removed pauses add up, at most once a second")
    func lockScreenPositionKeepsUp() async throws {
        let sentence: [PauseShorteningFixture.Section] = [.tone(seconds: 0.63), .silence(seconds: 2)]
        try await withController(Array(repeating: sentence, count: 14).flatMap(\.self)) { controller, downloaded in
            var isFinished = false
            controller.setEpisodeFinishedHandler { _, _ in isFinished = true }
            try controller.load(downloaded)
            controller.setRate(2)
            controller.play()
            // Other suites publish to the same info center, so only this episode's entries count.
            var shown: Set<TimeInterval> = []
            try await waitUntil {
                let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
                if !isFinished, info?[MPMediaItemPropertyTitle] as? String == downloaded.title {
                    shown.formUnion([doubleValue(info?[MPNowPlayingInfoPropertyElapsedPlaybackTime])].compactMap(\.self))
                }
                return isFinished
            }

            // Seven seconds, with a removed pause every half second.
            #expect((4...8).contains(shown.count))
        }
    }

    @available(macOS 27, *)
    private func withController(
        _ sections: [PauseShorteningFixture.Section],
        diagnostics: VoiceBoostAudioTapDiagnostics? = nil,
        _ body: (AVFoundationPlaybackController, Episode) async throws -> Void
    ) async throws {
        try await withController(PauseShorteningFixture.writeWave(sections), diagnostics: diagnostics, body)
    }

    @available(macOS 27, *)
    private func withController(
        _ makeFile: @autoclosure () throws -> URL,
        diagnostics: VoiceBoostAudioTapDiagnostics? = nil,
        _ body: (AVFoundationPlaybackController, Episode) async throws -> Void
    ) async throws {
        try await AVFoundationPlaybackTestGate.acquire()
        defer { AVFoundationPlaybackTestGate.release() }
        // Making the file blocks the main actor, which the test holding the gate plays on.
        let url = try makeFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = AVFoundationPlaybackController(voiceBoostTapDiagnostics: diagnostics)
        defer { controller.unload() }
        controller.setPlaybackDiagnosticsEnabled(true)
        controller.setVoiceBoostEnabled(false)
        controller.setPauseShorteningEnabled(true)
        try await body(controller, Episode(
            id: EpisodeID(rawValue: "downloaded"),
            podcastID: PodcastID(rawValue: "podcast"),
            podcastTitle: "Podcast",
            title: "Downloaded \(UUID().uuidString)",
            duration: nil,
            audioURL: url
        ))
    }

    /// What the engine and the player report meanwhile stays unhandled.
    private func holdMainActor(until condition: () -> Bool) throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {}
        try #require(condition(), "Timed out holding the main actor")
    }

    private func isShortening(_ controller: AVFoundationPlaybackController) -> Bool {
        controller.playbackDiagnosticsText.contains("playback.transport: pauseShortening")
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "Timed out waiting for the controller")
    }
}

@MainActor
private final class MediaClockLog {
    private(set) var samples: [PlaybackMediaClockSample] = []
    private var consumer: Task<Void, Never>?

    var lastPlayingPosition: TimeInterval {
        samples.last { $0.isPlaying }?.position ?? 0
    }

    init(_ controller: AVFoundationPlaybackController) {
        let stream = controller.mediaClockSamples()
        consumer = Task { [weak self] in
            for await sample in stream {
                self?.samples.append(sample)
            }
        }
    }

    func stop() {
        consumer?.cancel()
    }
}
