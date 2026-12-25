import Foundation
import OpenCastCore
import OpenCastPlayback
import SwiftData

extension OpenCastAppModel {
    static let progressiveMP3PreferenceKey = "playback.progressiveMP3"
    private static let disablesProgressiveMP3 = ProcessInfo.processInfo.arguments.contains("--opencast-disable-progressive-mp3")

    func progressiveMP3Download(
        for episode: Episode,
        autoplay: Bool,
        startPosition: TimeInterval
    ) -> ProgressiveMP3Download? {
        guard !Self.disablesProgressiveMP3, autoplay, startPosition == 0,
              playbackSettings.isPauseShorteningEnabled, !isNukingData,
              progressiveMP3Defaults.object(forKey: Self.progressiveMP3PreferenceKey) as? Bool != false,
              let url = episode.audioURL,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.pathExtension.lowercased() == "mp3",
              library.isActivelySubscribed(to: episode.podcastID.rawValue),
              autoDownloads.allowsPauseShorteningDownload(episodeID: episode.id.rawValue)
        else {
            return nil
        }
        return ProgressiveMP3Download(sourceURL: url)
    }

    @concurrent
    static func waitForProgressiveConnection(_ paths: AsyncStream<NetworkPathSnapshot>) async -> NetworkPathSnapshot {
        await withTaskGroup(of: NetworkPathSnapshot.self) { group in
            group.addTask {
                for await path in paths where path.isSatisfied {
                    return path
                }
                return .unavailable
            }
            group.addTask {
                try? await Task.sleep(for: ProgressiveMP3Download.recoveryTimeout)
                return .unavailable
            }
            defer { group.cancelAll() }
            return await group.next() ?? .unavailable
        }
    }

    func updatePauseShorteningDownloadObservation(modelContext: ModelContext) {
        guard playbackSettings.isPauseShorteningEnabled else {
            pauseShorteningDownloadObservationTask?.cancel()
            pauseShorteningDownloadObservationTask = nil
            autoDownloads.requestPauseShorteningDownload(of: nil, modelContext: modelContext)
            return
        }
        guard pauseShorteningDownloadObservationTask == nil else {
            return
        }

        pauseShorteningDownloadObservationTask = Task { [weak self] in
            var requested: (episodeID: String?, requiresWiFi: Bool?, generation: Int?) = (nil, nil, nil)
            for await stream in Observations({
                (
                    self?.pauseShorteningStreamEpisodeID,
                    self?.downloadSettings.autoDownloadsRequireWiFi,
                    self?.playback.progressiveDownload == nil ? nil : self?.playback.currentItemGeneration
                )
            }) {
                guard let self, !Task.isCancelled else {
                    return
                }
                // Buffering republishes the same stream, and a request that was dropped must stay so.
                guard stream != requested else {
                    continue
                }
                requested = stream
                let episode = stream.0 == nil ? nil : currentPlaybackEpisodeSnapshot
                autoDownloads.requestPauseShorteningDownload(
                    of: episode,
                    progressiveDownload: episode == nil ? nil : playback.progressiveDownload,
                    modelContext: modelContext
                )
            }
        }
    }

    func rememberCancelledDownload(episodeID: String, podcastID: String, modelContext: ModelContext) {
        // The download's show need not be the one playing.
        let isPauseShorteningOn = library.podcastPauseShorteningOverride(forPodcastID: podcastID)
            ?? playbackSettings.isGlobalPauseShorteningEnabled
        guard isPauseShorteningOn
            || downloadSettings.pauseShorteningDownloadMarks[episodeID]?.state == .made
        else {
            return
        }
        downloadSettings.updatePauseShorteningDownloadMarks(
            [episodeID: PauseShorteningDownloadMark(state: .cancelled, podcastID: podcastID)],
            modelContext: modelContext
        )
    }

    private var pauseShorteningStreamEpisodeID: String? {
        guard playbackSettings.isPauseShorteningEnabled, !isNukingData else {
            return nil
        }

        // The source identity is not observable; the generation moves with the item it reads.
        _ = playback.currentItemGeneration
        let isPlaybackRequested = playback.state.showsPauseButton
        guard isPlaybackRequested,
              playback.currentItemSourceIdentity?.kind == .networkStream,
              let episode = playback.currentEpisode,
              library.isActivelySubscribed(to: episode.podcastID.rawValue)
        else {
            return nil
        }
        return episode.id.rawValue
    }
}
