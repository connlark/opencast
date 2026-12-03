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
                        duration: candidate.duration, advanceRate: candidate.clock.advanceRate
                    )
                )
                try value.validate()
                let data = try JSONEncoder().encode(value)
                guard data.count <= ResumeWidgetSnapshot.maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var snapshotURL = url
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = true
                try snapshotURL.setResourceValues(resourceValues)
            } else {
                do { try FileManager.default.removeItem(at: url) }
                catch CocoaError.fileNoSuchFile { }
            }
            reload()
        } catch {
            logger.error("Unable to publish the local Resume widget snapshot.")
        }
    }
}
