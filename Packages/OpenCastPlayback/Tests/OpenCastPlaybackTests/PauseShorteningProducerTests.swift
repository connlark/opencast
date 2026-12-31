import AVFoundation
import Foundation
import OpenCastVoiceBoost
import Testing
@testable import OpenCastPlayback

struct PauseShorteningProducerTests {
    @available(macOS 27, *)
    @Test("Blocks cover the whole file in episode frames, with the middle of each pause left out")
    func coversTheFile() async throws {
        let url = try PauseShorteningFixture.writeWave(PauseShorteningFixture.pauses(2))
        defer { try? FileManager.default.removeItem(at: url) }

        let blocks = try await produce(url, from: 0)

        #expect(blocks.first?.episodeFrames.lowerBound == 0)
        #expect(blocks.last?.episodeFrames.upperBound == 220_500)
        #expect(zip(blocks, blocks.dropFirst()).allSatisfy {
            $0.episodeFrames.upperBound == $1.episodeFrames.lowerBound
        })
        #expect(blocks.reduce(0) { $0 + $1.frameCount } == 148_528)
        #expect(blocks.flatMap(\.splices).map(\.episodeFrame) == [84_319, 172_519])
    }

    @available(macOS 27, *)
    @Test("A start in the middle begins on the requested frame")
    func startsOnTheRequestedFrame() async throws {
        let url = try PauseShorteningFixture.writeWave([.silence(seconds: 1), .tone(seconds: 1)])
        defer { try? FileManager.default.removeItem(at: url) }

        let blocks = try await produce(url, from: 0.99)

        #expect(blocks.first?.episodeFrames.lowerBound == 43_659)
        #expect(blocks.flatMap(\.samples).firstIndex { $0 != 0 } == 882)
    }

    @available(macOS 27, *)
    @Test("A start in the middle of a resampled file matches a decode from its beginning")
    func startsInStepWhenResampling() async throws {
        let url = try PauseShorteningFixture.writeWave([.tone(seconds: 2)], channels: 1, sampleRate: 22_050)
        defer { try? FileManager.default.removeItem(at: url) }

        let whole = try await produce(url, from: 0).flatMap(\.samples)
        let part = try await produce(url, from: 100_001 / 44_100).flatMap(\.samples)

        #expect(part.prefix(8_820) == whole[200_002..<208_822])
    }

    @available(macOS 27, *)
    @Test("Audio the decoder returns past the file's duration is left out")
    func stopsAtTheDuration() async throws {
        let url = try await PauseShorteningFixture.writeMovieWithAudioPastItsDuration()
        defer { try? FileManager.default.removeItem(at: url) }
        let duration = try await AVURLAsset(url: url).load(.duration).seconds

        let end = try #require(try await produce(url, from: 0).last).episodeFrames.upperBound

        #expect((duration - 0.001...duration).contains(Double(end) / 44_100))
    }

    @available(macOS 27, *)
    @Test("A mono file is boosted to the level the audio tap gives it, not 3 dB below")
    func boostsMonoAsMono() async throws {
        // Loud enough to keep the gain under its limit.
        let url = try PauseShorteningFixture.writeWave([.tone(seconds: 10, amplitude: 0.1)], channels: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let tap = VoiceBoostProcessor(sampleRate: 44_100, channelCount: 1)
        var mono = PauseShorteningFixture.tone(seconds: 10, amplitude: 0.1)
        mono.withUnsafeMutableBufferPointer { tap.processInterleavedFloat32($0, frameCount: 441_000) }

        let voiceBoost = PauseShorteningVoiceBoost(configuration: .default, continuationState: nil, diagnostics: nil)
        _ = try await produce(url, from: 0, voiceBoost: voiceBoost)

        let gain = try #require(voiceBoost.captureContinuationState()).controlSnapshot.currentAutoGainDB
        #expect(abs(gain - tap.controlSnapshot.currentAutoGainDB) < 0.1)
    }

    @available(macOS 27, *)
    @Test("A file with no audio track fails")
    func requiresAnAudioTrack() async throws {
        let url = try PauseShorteningFixture.writeMovieWithoutTracks()
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: PauseShorteningError.noAudio) { try await produce(url, from: 0) }
    }

    @available(macOS 27, *)
    @Test("A file whose audio stops far short of its duration fails instead of ending")
    func failsWhenAudioEndsEarly() async throws {
        let url = try PauseShorteningFixture.writeMP3EndingEarly()
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: PauseShorteningError.audioEndedEarly) { try await produce(url, from: 0) }
    }

    @available(macOS 27, *)
    @Test("Decodes that start together all finish")
    func finishesDecodesThatStartTogether() async throws {
        let url = try PauseShorteningFixture.writeWave([.tone(seconds: 2)], channels: 1, sampleRate: 22_050)
        defer { try? FileManager.default.removeItem(at: url) }
        let finished = DispatchSemaphore(value: 0)
        // With the cooperative pool full, no test time limit fires and the blocked reads cannot be cancelled.
        Thread.detachNewThread {
            if finished.wait(timeout: .now() + 90) == .timedOut {
                fatalError("The decodes did not finish in time; reads are probably filling the cooperative pool")
            }
        }
        defer { finished.signal() }

        // The hang needs first reads that fill the pool right after their readers start. With the
        // producers built before the tasks, reads on the pool finish.
        let decodeCount = 2 * ProcessInfo.processInfo.activeProcessorCount
        let startLine = StartLine(count: decodeCount)
        try await withThrowingTaskGroup { group in
            for _ in 0..<decodeCount {
                group.addTask {
                    let producer = try await PauseShorteningProducer(
                        asset: AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]),
                        startTime: 0,
                        voiceBoost: PauseShorteningVoiceBoost(
                            configuration: VoiceBoostConfiguration(isEnabled: false),
                            continuationState: nil,
                            diagnostics: nil
                        )
                    )
                    await startLine.wait()
                    var blockCount = 0
                    while try await producer.next() != nil {
                        blockCount += 1
                    }
                    return blockCount
                }
            }
            for try await blockCount in group {
                #expect(blockCount > 0)
            }
        }
    }

    @available(macOS 27, *)
    @MainActor
    private func produce(
        _ url: URL,
        from startTime: TimeInterval,
        voiceBoost: PauseShorteningVoiceBoost = PauseShorteningVoiceBoost(
            configuration: VoiceBoostConfiguration(isEnabled: false),
            continuationState: nil,
            diagnostics: nil
        )
    ) async throws -> [PauseShorteningBlock] {
        // Reads that start together can fill the cooperative pool, and then none of them returns.
        try await AVFoundationPlaybackTestGate.acquire()
        defer { AVFoundationPlaybackTestGate.release() }
        let producer = try await PauseShorteningProducer(
            asset: AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]),
            startTime: startTime,
            voiceBoost: voiceBoost
        )
        var blocks: [PauseShorteningBlock] = []
        while let block = try await producer.next() {
            blocks.append(block)
        }
        return blocks
    }
}

private actor StartLine {
    private var missing: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(count: Int) {
        missing = count
    }

    func wait() async {
        missing -= 1
        if missing == 0 {
            waiting.forEach { $0.resume() }
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }
}
