import Foundation
import Testing
@testable import OpenCast

struct ResumeWidgetPublisherTests {
    @Test func removingContentInvalidatesAnInFlightArtworkRequest() async throws {
        let directory = URL.temporaryDirectory.appending(path: "widget-publisher-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = ResumeWidgetArtworkGate()
        let publisher = ResumeWidgetPublisher(directory: directory, loadArtwork: { url in
            if url != nil { return await gate.load() }
            return nil
        }, reload: {})
        await publisher.publish(nil)
        let candidate = ResumeWidgetCandidate(
            episodeID: "episode", title: "Episode", showTitle: "Show", artworkURL: URL(string: "https://example.com/art.jpg"),
            artworkRevision: nil, progressBucket: 0, progressBoundaryID: 0, itemGeneration: 0, isPlaying: false, duration: nil,
            clock: .init(position: 0, readAt: .now, advanceRate: 0)
        )
        let pending = Task { await publisher.publish(candidate) }
        await gate.waitUntilStarted()
        await publisher.publish(nil)
        await gate.complete()
        await pending.value
        #expect(try ResumeWidgetSnapshot.read(from: directory) == nil)
    }

    @Test("A rewrite writes the playing candidate whose write failed")
    func rewriteWritesACandidateWhoseWriteFailed() async throws {
        let directory = URL.temporaryDirectory.appending(path: "widget-publisher-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let publisher = ResumeWidgetPublisher(directory: directory, loadArtwork: { _ in nil }, reload: {})
        let candidate = ResumeWidgetCandidate(
            episodeID: "episode", title: "Episode", showTitle: "Show", artworkURL: nil, artworkRevision: nil,
            progressBucket: 0, progressBoundaryID: 0, itemGeneration: 0, isPlaying: true, duration: 600,
            clock: .init(position: 0, readAt: .now, advanceRate: 1)
        )
        await publisher.publish(candidate)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        await publisher.rewrite(candidate)

        #expect(try ResumeWidgetSnapshot.read(from: directory)?.playback?.isPlaying == true)
    }
}
