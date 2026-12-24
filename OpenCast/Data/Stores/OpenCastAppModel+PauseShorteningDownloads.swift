import Foundation
import OpenCastPlayback
import SwiftData

extension OpenCastAppModel {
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
            var requested: (episodeID: String?, requiresWiFi: Bool?) = (nil, nil)
            for await stream in Observations({
                (self?.pauseShorteningStreamEpisodeID, self?.downloadSettings.autoDownloadsRequireWiFi)
            }) {
                guard let self, !Task.isCancelled else {
                    return
                }
                // Buffering republishes the same stream, and a request that was dropped must stay so.
                guard stream != requested else {
                    continue
                }
                requested = stream
                autoDownloads.requestPauseShorteningDownload(
                    of: stream.0 == nil ? nil : currentPlaybackEpisodeSnapshot,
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
