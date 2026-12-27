import Foundation
import OpenCastPlayback
import UIKit

extension OpenCastAppModel {
    /// Outlives any one scene: a launch for an intent or for CarPlay never builds the phone scene.
    func startResumeWidgetPublication() {
        guard let publisher = resumeWidgetPublisher else {
            return
        }

        // Posted on the main thread, and the process may end as soon as the observer returns.
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            publisher.stopPlaying(at: .now)
        }
        Task { [weak self] in
            for await publication in Observations({ self?.resumeWidgetPublication }) {
                guard let publication else {
                    return
                }
                if case .known(let candidate) = publication {
                    await publisher.publish(candidate)
                }
            }
        }
    }

    func publishResumeWidget() async {
        // Before the restore, an empty player says nothing about the listener's episode.
        guard hasRestoredPlaybackSurface, let resumeWidgetPublisher,
              case .known(let candidate) = resumeWidgetPublication
        else {
            return
        }

        await resumeWidgetPublisher.rewrite(candidate)
    }

    private var resumeWidgetPublication: ResumeWidgetPublication {
        guard let current = playback.currentEpisode,
              library.isActivelySubscribed(to: current.podcastID.rawValue),
              let episode = episodeSnapshot(for: current.id.rawValue)
        else {
            // A failed load can leave subscriptions without their episodes: no candidate proves nothing.
            if case .failed = library.state {
                return .libraryUnavailable
            }
            return .known(nil)
        }

        let position = playback.position.isFinite ? max(playback.position, 0) : 0
        let state = playback.state
        return .known(ResumeWidgetCandidate(
            episodeID: episode.episodeID,
            title: String(episode.title.prefix(512)),
            showTitle: String(episode.podcastTitle.prefix(512)),
            artworkURL: current.artworkURL,
            artworkRevision: library.artworkPreview(for: episode)?.sourceHash,
            progressBucket: Int(exactly: (position / ResumeWidgetSnapshot.progressBucketLength).rounded(.down)) ?? .max,
            progressBoundaryID: playback.progressBoundaryID,
            itemGeneration: playback.currentItemGeneration,
            isPlaying: state.showsPauseButton,
            duration: playback.duration,
            clock: ResumeWidgetCandidate.Clock(
                position: position,
                readAt: .now,
                advanceRate: state == .playing ? Double(playback.rate) : 0
            ),
            estimatedDuration: playback.duration == nil ? playback.presentationDuration : nil
        ))
    }
}

private nonisolated enum ResumeWidgetPublication: Sendable {
    case libraryUnavailable
    case known(ResumeWidgetCandidate?)
}
