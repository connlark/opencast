import Foundation
import WidgetKit
import os

actor ResumeWidgetPublisher {
    static let shared = ResumeWidgetPublisher()
    private var newestCandidate: ResumeWidgetCandidate?
    private var generation = 0
    private var settledGeneration = 0
    private var settlementWaiters: [CheckedContinuation<Void, Never>] = []
    private let directory: URL?
    private let loadArtwork: @Sendable (URL?) async -> Data?
    private let reload: @Sendable () -> Void
    private let logger = Logger(subsystem: "com.connor.opencast", category: "ResumeWidget")

    init(
        directory: URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ResumeWidgetSnapshot.appGroup),
        loadArtwork: @escaping @Sendable (URL?) async -> Data? = { await ResumeWidgetArtwork.load($0) },
        reload: @escaping @Sendable () -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: ResumeWidgetSnapshot.kind) }
    ) {
        self.directory = directory
        self.loadArtwork = loadArtwork
        self.reload = reload
    }

    /// Returns once the newest candidate submitted has been written or has failed to be, also
    /// when this call was superseded by it.
    func publish(_ candidate: ResumeWidgetCandidate?) async {
        // An equal candidate never resubmits, even after a failed write: each playing tick would retry it.
        if generation == 0 || candidate != newestCandidate {
            await submit(candidate)
        }
        await settlement()
    }

    /// Writes an equal candidate too: after a late or failed write the tile can show an overdue
    /// snapshot that only a fresh clock corrects.
    func rewrite(_ candidate: ResumeWidgetCandidate?) async {
        await submit(candidate)
        await settlement()
    }

    private func settlement() async {
        while settledGeneration != generation {
            await withCheckedContinuation { settlementWaiters.append($0) }
        }
    }

    private func submit(_ candidate: ResumeWidgetCandidate?) async {
        generation += 1
        let request = generation
        newestCandidate = candidate
        let artwork = await loadArtwork(candidate?.artworkURL)
        guard request == generation else {
            return
        }
        write(candidate, artwork: artwork)
        settledGeneration = request
        for waiter in settlementWaiters {
            waiter.resume()
        }
        settlementWaiters.removeAll()
    }

    private func write(_ candidate: ResumeWidgetCandidate?, artwork: Data?) {
        do {
            guard let directory else {
                throw CocoaError(.fileNoSuchFile)
            }
            let url = directory.appending(path: ResumeWidgetSnapshot.filename)
            if let candidate {
                let value = ResumeWidgetSnapshot(
                    episodeID: candidate.episodeID, title: candidate.title, showTitle: candidate.showTitle,
                    updatedAt: candidate.clock.readAt, progressBucket: candidate.progressBucket, artwork: artwork,
                    playback: ResumeWidgetSnapshot.Playback(
                        isPlaying: candidate.isPlaying, position: candidate.clock.position,
                        duration: candidate.duration, advanceRate: candidate.clock.advanceRate,
                        estimatedDuration: candidate.estimatedDuration
                    )
                )
                try Self.store(value, at: url)
            } else {
                do { try FileManager.default.removeItem(at: url) }
                catch CocoaError.fileNoSuchFile { }
            }
            reload()
        } catch {
            logger.error("Unable to publish the local Resume widget snapshot.")
        }
    }

    /// For a process that is ending: synchronous, and never waits for the actor.
    nonisolated func stopPlaying(at date: Date) {
        guard let directory,
              let value = try? ResumeWidgetSnapshot.read(from: directory),
              let playback = value.playback,
              value.tile(at: date).isPlaying
        else {
            return
        }
        let stopped = ResumeWidgetSnapshot(
            episodeID: value.episodeID, title: value.title, showTitle: value.showTitle, updatedAt: date,
            progressBucket: value.progressBucket, artwork: value.artwork,
            playback: ResumeWidgetSnapshot.Playback(
                isPlaying: false,
                position: playback.position + playback.advanceRate * max(0, date.timeIntervalSince(value.updatedAt)),
                duration: playback.duration, advanceRate: 0, estimatedDuration: playback.estimatedDuration
            )
        )
        do {
            try Self.store(stopped, at: directory.appending(path: ResumeWidgetSnapshot.filename))
            reload()
        } catch {
            logger.error("Unable to stop the local Resume widget snapshot.")
        }
    }

    private static func store(_ value: ResumeWidgetSnapshot, at url: URL) throws {
        try value.validate()
        let data = try JSONEncoder().encode(value)
        guard data.count <= ResumeWidgetSnapshot.maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var snapshotURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try snapshotURL.setResourceValues(resourceValues)
    }
}
