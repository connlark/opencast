import AVFoundation
import Foundation
import OpenCastCore
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Playback progress persistence")
struct PlaybackProgressPersistenceTests {
    @Test("Progress persists from a scene-independent owner")
    func persistsProgressWithoutAScene() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let appModel = OpenCastAppModel(
            localLibraryCacheStore: SQLiteLocalLibraryCacheStore.inMemory(),
            allowsAutomaticFeedRefresh: false
        )
        let episode = Episode(
            id: EpisodeID(rawValue: "persistence-episode"),
            podcastID: PodcastID(rawValue: "https://example.com/feed.xml"),
            podcastTitle: "Example Show",
            title: "Example Episode",
            duration: 600,
            audioURL: URL(string: "https://example.com/persistence-episode.mp3")
        )

        appModel.startPlaybackProgressPersistence(modelContext: context)
        try appModel.playback.load(episode, startPosition: 42)
        appModel.playback.pause()

        #expect(
            await waitUntil {
                (try? context.fetch(FetchDescriptor<EpisodeProgressRecord>()))?
                    .first { $0.episodeID == episode.id.rawValue }?
                    .position == 42
            }
        )
    }

    @Test("Flushing an unchanged episode saves nothing and bumps no updatedAt")
    func flushWithUnchangedEpisodeIsNoOp() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let appModel = OpenCastAppModel(
            localLibraryCacheStore: SQLiteLocalLibraryCacheStore.inMemory(),
            allowsAutomaticFeedRefresh: false
        )
        let episode = Episode(
            id: EpisodeID(rawValue: "no-op-flush-episode"),
            podcastID: PodcastID(rawValue: "https://example.com/feed.xml"),
            podcastTitle: "Example Show",
            title: "Example Episode",
            duration: 600,
            audioURL: URL(string: "https://example.com/no-op-flush-episode.mp3")
        )

        try appModel.playback.load(episode, startPosition: 42)
        appModel.playback.pause()
        appModel.flushPlaybackProgress(modelContext: context)

        let preferenceKey = "playback.lastEpisodeID"
        let preferences = try context.fetch(FetchDescriptor<LocalPreferenceRecord>())
            .filter { $0.key == preferenceKey }
        let record = try #require(preferences.first)
        #expect(record.value == episode.id.rawValue)
        let updatedAtAfterFirstFlush = record.updatedAt
        let selfSaveCountAfterFirstFlush = appModel.library.syncedStoreSelfSaveCount

        try await Task.sleep(for: .milliseconds(20))
        appModel.flushPlaybackProgress(modelContext: context)

        #expect(record.updatedAt == updatedAtAfterFirstFlush)
        #expect(appModel.library.syncedStoreSelfSaveCount == selfSaveCountAfterFirstFlush)
        let preferencesAfterSecondFlush = try context.fetch(FetchDescriptor<LocalPreferenceRecord>())
            .filter { $0.key == preferenceKey }
        #expect(preferencesAfterSecondFlush.count == preferences.count)
    }

    @Test("Periodic synced flush runs on a minute cadence")
    func periodicFlushRunsOnMinuteCadence() {
        #expect(OpenCastAppModel.playbackProgressPersistenceInterval == .seconds(60))
    }

    @Test("A seek boundary flushes immediately regardless of tick phase")
    func seekBoundaryFlushesImmediately() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let appModel = OpenCastAppModel(
            localLibraryCacheStore: SQLiteLocalLibraryCacheStore.inMemory(),
            allowsAutomaticFeedRefresh: false
        )
        let episode = Episode(
            id: EpisodeID(rawValue: "seek-boundary-episode"),
            podcastID: PodcastID(rawValue: "https://example.com/feed.xml"),
            podcastTitle: "Example Show",
            title: "Example Episode",
            duration: 600,
            audioURL: URL(string: "https://example.com/seek-boundary-episode.mp3")
        )

        appModel.startPlaybackProgressPersistence(modelContext: context)
        try appModel.playback.load(episode, startPosition: 42)
        appModel.playback.seek(to: 100)

        // The wait ceiling is half the periodic interval, so only the
        // boundary flush can satisfy it.
        #expect(
            await waitUntil {
                (try? context.fetch(FetchDescriptor<EpisodeProgressRecord>()))?
                    .first { $0.episodeID == episode.id.rawValue }?
                    .position == 100
            }
        )
    }

    @Test("Dismissing an episode with shortened pauses saves what was heard", .timeLimit(.minutes(1)))
    func dismissalSavesTheHeardPosition() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let appModel = OpenCastAppModel(
            localLibraryCacheStore: SQLiteLocalLibraryCacheStore.inMemory(),
            allowsAutomaticFeedRefresh: false
        )
        let audioURL = try writeTone(seconds: 10)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let playback = appModel.playback
        playback.setPauseShorteningEnabled(true)
        try playback.load(Episode(
            id: EpisodeID(rawValue: "heard-position-episode"),
            podcastID: PodcastID(rawValue: "https://example.com/feed.xml"),
            podcastTitle: "Example Show",
            title: "Example Episode",
            audioURL: audioURL
        ))
        let clock = playback.mediaClockSamples()
        playback.play()
        // `position` moves once a second, so this is between two of its updates.
        var heard: TimeInterval = 0
        for await sample in clock where sample.position > playback.position + 0.5 {
            heard = sample.position
            break
        }

        appModel.dismissCurrentPlayback(modelContext: context)

        let progress = try #require(context.fetch(FetchDescriptor<EpisodeProgressRecord>()).first)
        #expect(progress.position >= heard)
    }

    private func writeTone(seconds: Double) throws -> URL {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 44_100)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData)[0]
        for frame in 0..<Int(buffer.frameLength) {
            samples[frame] = 0.1 * sin(0.0627 * Float(frame))
        }
        let url = FileManager.default.temporaryDirectory.appending(path: "opencast-tone-\(UUID().uuidString).wav")
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }

    /// Deliberately shorter than the shared helper: these waits mean "sooner
    /// than the 60-second periodic flush", so the ceiling is half of it.
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }
}
