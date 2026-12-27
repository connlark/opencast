import Foundation
import OpenCastCore
import OpenCastPlayback
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Resume widget publication")
struct ResumeWidgetPublicationTests {
    @Test("The Resume widget shows time left for a paused Clever Speed stream without measuring its length")
    func streamTimeLeft() async throws {
        let directory = URL.temporaryDirectory.appending(path: "widget-stream-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let publisher = ResumeWidgetPublisher(directory: directory, loadArtwork: { _ in nil }, reload: {})
        let feed = "https://example.com/widget.xml"
        let source = try #require(URL(string: "https://example.com/widget.mp3"))
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        context.insert(SubscriptionRecord(feedURL: feed, title: "A Show"))
        try context.save()
        let cache = SQLiteLocalLibraryCacheStore.inMemory()
        let podcast = Podcast(id: PodcastID(rawValue: feed), feedURL: try #require(URL(string: feed)), title: "A Show")
        let episode = Episode(id: EpisodeID(rawValue: "episode"), podcastID: podcast.id, podcastTitle: "A Show",
                              title: "An Episode", duration: 120, audioURL: source)
        try await cache.upsertCache(from: FeedSnapshot(podcast: podcast, episodes: [episode]), refreshedAt: .now)
        let model = OpenCastAppModel(localLibraryCacheStore: cache, allowsAutomaticFeedRefresh: false, resumeWidgetPublisher: publisher)
        await model.ensurePlaybackSurfaceHydrated(modelContext: context)
        defer { model.playback.unload() }
        try model.playback.load(episode, startPosition: 40, progressiveDownload: .streaming(sourceURL: source), pauseShorteningEnabled: true)
        try #require(model.playback.presentationDuration == 120)
        try #require(model.playback.duration == nil)
        await model.publishResumeWidget()
        let snapshot = try #require(try ResumeWidgetSnapshot.read(from: directory))
        #expect(snapshot.tile(at: snapshot.updatedAt) == ResumeWidgetSnapshot.Tile(isPlaying: false, timeLeft: 80))
        #expect(model.playback.progressiveDownload?.streamMetrics.requestCount == 0)
    }

    @Test("Play and pause through system actions reach the widget's snapshot without a scene")
    func playAndPausePublishWithoutAScene() async throws {
        let directory = URL.temporaryDirectory.appending(path: "widget-publication-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let publisher = ResumeWidgetPublisher(directory: directory, loadArtwork: { _ in nil }, reload: {})
        let feed = "https://example.com/widget.xml"
        let source = URL(string: "https://example.com/widget.mp3")!
        let fileStore = EpisodeDownloadFileStore(baseDirectory: directory)
        let relativePath = fileStore.relativePath(episodeID: "episode", sourceAudioURL: source)
        try fileStore.prepareDownloadsDirectory()
        _ = try PCM16WAVWriter.write(to: fileStore.fileURL(relativePath: relativePath), durationSeconds: 120) { _ in 0 }
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        context.insert(SubscriptionRecord(feedURL: feed, title: "A Show"))
        context.insert(EpisodeDownloadRecord(episodeID: "episode", podcastID: feed, sourceAudioURL: source.absoluteString, localRelativePath: relativePath, state: .completed))
        context.insert(EpisodeProgressRecord(episodeID: "episode", podcastID: feed, position: 40, duration: 120, updatedAt: .now))
        try context.save()
        let cache = SQLiteLocalLibraryCacheStore.inMemory()
        let podcastID = PodcastID(rawValue: feed)
        let episode = Episode(id: EpisodeID(rawValue: "episode"), podcastID: podcastID, podcastTitle: "A Show", title: "An Episode", duration: 120, audioURL: source)
        try await cache.upsertCache(from: FeedSnapshot(podcast: Podcast(id: podcastID, feedURL: URL(string: feed)!, title: "A Show"), episodes: [episode]), refreshedAt: .now)
        let model = OpenCastAppModel(localLibraryCacheStore: cache, downloads: DownloadStore(fileStore: fileStore), allowsAutomaticFeedRefresh: false, resumeWidgetPublisher: publisher)

        try await model.systemActions.perform(.playEpisode("episode"), modelContext: context)
        defer { model.playback.unload() }
        try #require(await waitUntil {
            let playback = (try? ResumeWidgetSnapshot.read(from: directory))?.playback
            return playback?.isPlaying == true && playback?.advanceRate == 1
        })
        try await model.systemActions.perform(.pause, modelContext: context)

        #expect(model.playback.state == .paused)
        #expect(await waitUntil {
            (try? ResumeWidgetSnapshot.read(from: directory))?.playback
                == ResumeWidgetSnapshot.Playback(isPlaying: false, position: model.playback.position, duration: 120, advanceRate: 0)
        })
        // Fresh progress resumes through the tier-1 smart rewind (3 s).
        #expect(model.playback.position >= 37)
    }
}
