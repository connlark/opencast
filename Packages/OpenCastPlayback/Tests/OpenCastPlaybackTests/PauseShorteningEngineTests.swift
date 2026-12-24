import Foundation
import OpenCastVoiceBoost
import Testing
@testable import OpenCastPlayback

@MainActor
struct PauseShorteningEngineTests {
    @available(macOS 27, *)
    @Test("Playing a file to its end reports its duration, then the end")
    func playsToTheEnd() async throws {
        try await withEngine(PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(2))) { engine, log in
            engine.play(rate: 3)
            try await waitUntil { log.endedCount > 0 }

            #expect(log.readyDurations == [5])
            #expect(engine.currentTime == 5)
            #expect(!engine.isAudible)
        }
    }

    @available(macOS 27, *)
    @Test("The episode clock gains what each pause gave up, and no more")
    func clockGainsRemovedAudio() async throws {
        try await withEngine(PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(5))) { engine, log in
            try await waitUntil { !log.readyDurations.isEmpty }
            log.measureGain(from: 0, rate: 2)
            engine.play(rate: 2)
            try await waitUntil { log.endedCount > 0 }

            #expect(log.gainAtMost > 3.5)
            #expect(log.gainAtLeast < 4.081)
        }
    }

    @available(macOS 27, *)
    @Test("Pausing holds the time, and playing goes on from it")
    func pauseHoldsTheTime() async throws {
        try await withEngine(PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(5))) { engine, _ in
            engine.play(rate: 1)
            try await waitUntil { engine.currentTime > 0.3 }
            engine.pause()
            let pausedTime = engine.currentTime
            #expect(!engine.isAudible)
            try await Task.sleep(for: .milliseconds(300))
            #expect(engine.currentTime == pausedTime)

            engine.play(rate: 1)
            try await waitUntil { engine.currentTime > pausedTime + 0.3 }
        }
    }

    @available(macOS 27, *)
    @Test("A seek lands on its target, and pauses after it are shortened")
    func seekLandsAndKeepsShortening() async throws {
        try await withEngine(PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(5))) { engine, log in
            engine.play(rate: 1)
            try await waitUntil { engine.currentTime > 0.3 }
            engine.pause()
            var results: [Bool] = []
            engine.seek(to: 6.5) { results.append($0) }
            try await waitUntil { !results.isEmpty }
            #expect(results == [true])
            #expect(engine.currentTime == 6.5)

            log.measureGain(from: 6.5, rate: 1)
            engine.play(rate: 1)
            try await waitUntil { log.endedCount > 0 }
            #expect(log.gainAtMost > 1.4)
            #expect(log.gainAtLeast < 1.633)
        }
    }

    @available(macOS 27, *)
    @Test("A seek overtaken by a later one completes with false")
    func overtakenSeekFails() async throws {
        try await withEngine(PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(5))) { engine, _ in
            var results: [String] = []
            engine.seek(to: 2) { results.append("first \($0)") }
            engine.seek(to: 4) { results.append("second \($0)") }
            try await waitUntil { results.count == 2 }

            #expect(results == ["first false", "second true"])
            #expect(engine.currentTime == 4)
        }
    }

    @available(macOS 27, *)
    @Test("A seek to the end from inside an event completes, then ends the episode")
    func seekToTheEndEnds() async throws {
        try await withEngine(PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(5))) { engine, log in
            var results: [Bool] = []
            var endedCountAtCompletion: Int?
            log.handler = { event in
                guard case .boundary = event else { return }
                engine.seek(to: 11) {
                    results.append($0)
                    endedCountAtCompletion = log.endedCount
                }
            }
            engine.setBoundaries([0.5])
            engine.play(rate: 1)
            try await waitUntil { log.endedCount > 0 }

            #expect(results == [true])
            #expect(endedCountAtCompletion == 0)
            #expect(engine.currentTime == 11)
        }
    }

    @available(macOS 27, *)
    @Test("A boundary inside a removed pause is crossed at the splice, once and on time")
    func boundaryInsideRemovedPause() async throws {
        try await withEngine(PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(5))) { engine, log in
            engine.setBoundaries([1.5])
            engine.play(rate: 1)
            try await waitUntil { engine.currentTime > 3 }

            #expect(log.boundaries.map(\.time) == [1.5])
            let boundary = try #require(log.boundaries.first)
            #expect((0..<0.25).contains(boundary.lateness))
            #expect(abs(boundary.reportedAt - boundary.lateness - 1.912) < 0.01)
        }
    }

    @available(macOS 27, *)
    @Test("A boundary crossed while a tick is being handled is still reported on time")
    func boundaryCrossedDuringATick() async throws {
        try await withEngine(PauseShorteningFixture.writeWave([.tone(seconds: 5)])) { engine, log in
            log.handler = { if case .tick = $0 { Thread.sleep(forTimeInterval: 0.1) } }
            engine.setBoundaries([1.05])
            engine.play(rate: 1)
            try await waitUntil { !log.boundaries.isEmpty }

            #expect(log.boundaries[0].lateness < 0.25)
        }
    }

    @available(macOS 27, *)
    @Test("Replacing the boundaries keeps a crossing not yet reported, and adds none already passed")
    func replacedBoundariesKeepACrossing() async throws {
        try await withEngine(PauseShorteningFixture.writeWave([.tone(seconds: 5)])) { engine, log in
            engine.setBoundaries([0.5, 0.52])
            engine.play(rate: 1)
            try await waitUntil { engine.currentTime > 0.3 }
            let deadline = ContinuousClock.now + .seconds(10)
            while engine.currentTime < 0.6, ContinuousClock.now < deadline {}
            try #require(engine.currentTime >= 0.6, "The clock stopped")
            engine.setBoundaries([0.5, 0.55])
            try await waitUntil { engine.currentTime > 1.2 }

            #expect(log.boundaries.map(\.time) == [0.5])
        }
    }

    @available(macOS 27, *)
    @Test("Voice Boost starts from the level it is given and keeps it across a seek")
    func voiceBoostHistoryCarries() async throws {
        let processor = VoiceBoostProcessor(sampleRate: 44_100, channelCount: 2)
        var stereo = PauseShorteningFixture.tone(seconds: 10).flatMap { [$0, $0] }
        stereo.withUnsafeMutableBufferPointer { processor.processInterleavedFloat32($0, frameCount: 441_000) }
        let seed = processor.continuationState
        #expect(seed.integratedBlockCount >= 40)

        try await withEngine(
            PauseShorteningFixture.writeWave([.tone(seconds: 20)]),
            voiceBoostConfiguration: .default,
            voiceBoostContinuationState: seed
        ) { engine, log in
            try await waitUntil { !log.readyDurations.isEmpty }
            let early = try #require(engine.captureVoiceBoostContinuationState())
            #expect(early.integratedBlockCount >= seed.integratedBlockCount)
            #expect(abs(early.controlSnapshot.currentAutoGainDB - seed.controlSnapshot.currentAutoGainDB) < 0.1)

            var hasLanded = false
            engine.seek(to: 12) { hasLanded = $0 }
            try await waitUntil { hasLanded }
            let late = try #require(engine.captureVoiceBoostContinuationState())
            #expect(late.integratedBlockCount >= early.integratedBlockCount)
            #expect(abs(late.controlSnapshot.currentAutoGainDB - seed.controlSnapshot.currentAutoGainDB) < 0.1)
        }
    }

    @available(macOS 27, *)
    @Test("A start far past anything a file can hold ends at the duration")
    func startsFarPastTheEnd() async throws {
        try await withEngine(
            PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(2)), startPosition: 1e300
        ) { engine, log in
            engine.play(rate: 1)
            try await waitUntil { log.endedCount > 0 }

            #expect(engine.currentTime == 5)
        }
    }

    @available(macOS 27, *)
    @Test("A file it cannot decode fails once and is never ready")
    func undecodableFileFails() async throws {
        let page = Data(String(repeating: "<p>404 Not Found</p>", count: 200).utf8)
        try await withEngine(PauseShorteningFixture.write(page, fileExtension: "mp3")) { engine, log in
            engine.play(rate: 1)
            try await waitUntil { log.failureCount > 0 }

            #expect(log.failureCount == 1)
            #expect(log.readyDurations.isEmpty)
        }
    }

    @available(macOS 27, *)
    @Test("Damage in the middle of a file fails instead of ending the episode")
    func damageMidFileFails() async throws {
        try await withEngine(PauseShorteningFixture.writeAACDamagedInTheMiddle()) { engine, log in
            engine.play(rate: 3)
            try await waitUntil { log.failureCount + log.endedCount > 0 }

            #expect(log.failureCount == 1)
            #expect(log.readyDurations.count == 1)
            #expect(log.endedCount == 0)
        }
    }

    @available(macOS 27, *)
    @Test("Invalidating while playing fails a pending seek and silences every event")
    func invalidateStopsEverything() async throws {
        try await withEngine(PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(5))) { engine, log in
            engine.setBoundaries([4.2])
            engine.play(rate: 3)
            try await waitUntil { engine.currentTime > 0.3 }
            var results: [Bool] = []
            engine.seek(to: 4) { results.append($0) }
            let eventCount = log.eventCount
            engine.invalidate()
            #expect(results == [false])
            try await Task.sleep(for: .milliseconds(500))
            #expect(log.eventCount == eventCount)
        }
    }

    @available(macOS 27, *)
    private func withEngine(
        _ url: URL,
        startPosition: TimeInterval = 0,
        voiceBoostConfiguration: VoiceBoostConfiguration = VoiceBoostConfiguration(isEnabled: false),
        voiceBoostContinuationState: VoiceBoostContinuationState? = nil,
        _ body: (PauseShorteningEngine, PauseShorteningEventLog) async throws -> Void
    ) async throws {
        defer { try? FileManager.default.removeItem(at: url) }
        try await AVFoundationPlaybackTestGate.acquire()
        defer { AVFoundationPlaybackTestGate.release() }
        let log = PauseShorteningEventLog()
        let engine = PauseShorteningEngine(
            fileURL: url,
            startPosition: startPosition,
            voiceBoostConfiguration: voiceBoostConfiguration,
            voiceBoostContinuationState: voiceBoostContinuationState,
            onEvent: { log.record($0) }
        )
        log.engine = engine
        defer {
            engine.invalidate()
            log.handler = nil
        }
        try await body(engine, log)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "Timed out waiting for the engine")
    }
}
