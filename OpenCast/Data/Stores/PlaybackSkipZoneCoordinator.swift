import Foundation
import Observation
import OpenCastPlayback

@Observable
final class PlaybackSkipZoneCoordinator {
    private(set) var displayOnlySkipZones: [PlaybackSkipZone] = []

    @ObservationIgnored private let playback: AVFoundationPlaybackController
    @ObservationIgnored private let downloads: DownloadStore
    @ObservationIgnored private let transcriptions: EpisodeTranscriptionStore
    @ObservationIgnored private let adAnalyses: EpisodeAdAnalysisStore
    @ObservationIgnored private let analysisKeys: AnalysisProviderKeyStore
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var installedEpisodeID: String?
    @ObservationIgnored private var installedCustomEndpointID: UUID?
    private var installedCustomAnalysis = false

    var currentZoneCount: Int {
        playback.skipZones.count + (installedCustomAnalysis ? displayOnlySkipZones.count : 0)
    }

    init(
        playback: AVFoundationPlaybackController,
        downloads: DownloadStore,
        transcriptions: EpisodeTranscriptionStore,
        adAnalyses: EpisodeAdAnalysisStore,
        analysisKeys: AnalysisProviderKeyStore
    ) {
        self.playback = playback
        self.downloads = downloads
        self.transcriptions = transcriptions
        self.adAnalyses = adAnalyses
        self.analysisKeys = analysisKeys
    }

    /// Zones attach a beat after playback starts: the documents load and fingerprint off the main
    /// actor so `play()` never blocks on the decode.
    func refreshForCurrentEpisode() {
        refreshTask?.cancel()
        guard let episode = playback.currentEpisode else {
            refreshTask = nil
            install(.empty, forEpisodeID: nil)
            return
        }

        let episodeID = episode.id.rawValue
        var didSwitchSource = false
        if let download = downloads.record(for: episodeID),
           download.podcastID == episode.podcastID.rawValue,
           let fileURL = downloads.localFileURL(for: download),
           downloads.downloadedFileExists(for: download) {
            didSwitchSource = playback.useDownloadedAudio(at: fileURL, for: episode.id)
        }
        if installedEpisodeID != episodeID || didSwitchSource || !isPlaybackAligned(
            episodeID: episodeID,
            sourceSHA256: transcriptions.record(for: episodeID)?.sourceFileSHA256 ?? ""
        ) {
            // `playback.load` already reset the auto-skip tier; clearing the display tier with it
            // keeps both tiers coherent while the new documents load.
            install(.empty, forEpisodeID: episodeID)
        }
        refreshTask = Task { [weak self] in
            guard let self else {
                return
            }

            let loaded = await loadCurrentAnalysis(episodeID: episodeID)
            guard !Task.isCancelled, playback.currentEpisode?.id.rawValue == episodeID else {
                return
            }
            guard let loaded, isPlaybackAligned(episodeID: episodeID, sourceSHA256: loaded.sourceSHA256) else {
                install(.empty, forEpisodeID: episodeID)
                return
            }
            install(zoneTiers(for: loaded), forEpisodeID: episodeID, document: loaded.document)
        }
    }

    func customAutoSkipChanged() {
        guard let installedCustomEndpointID, installedEpisodeID == playback.currentEpisode?.id.rawValue else { return }
        if installedCustomEndpointID != analysisKeys.customAutoSkipID {
            guard !playback.skipZones.isEmpty else { return }
            playback.setSkipZones([])
        }
        refreshForCurrentEpisode()
    }

    func refreshIfCurrentEpisode(episodeID: String) {
        guard playback.currentEpisode?.id.rawValue == episodeID else {
            return
        }

        refreshForCurrentEpisode()
    }

    func waitForRefresh() async {
        await refreshTask?.value
    }

    /// Counts detected zones even when source alignment keeps playback from using them.
    func zoneCountAfterPass(for episode: EpisodeListItemSnapshot) async -> Int {
        if playback.currentEpisode?.id.rawValue == episode.episodeID {
            refreshForCurrentEpisode()
            await refreshTask?.value
        }

        guard let loaded = await loadCurrentAnalysis(episodeID: episode.episodeID) else { return 0 }
        let tiers = zoneTiers(for: loaded)
        return tiers.autoSkip.count + (loaded.document.isCustomAnalysis ? tiers.displayOnly.count : 0)
    }

    func undoLastAutoSkip() {
        guard let target = NowPlayingAutoSkipUndo.seekTarget(
            for: playback.lastAutoSkipEvent,
            zones: playback.skipZones
        ) else {
            return
        }

        playback.seek(to: target, intent: NowPlayingAutoSkipUndo.seekIntent)
    }

    private typealias LoadedAnalysis = (document: EpisodeAdAnalysisDocument, duration: TimeInterval, sourceSHA256: String)

    private func loadCurrentAnalysis(episodeID: String) async -> LoadedAnalysis? {
        guard adAnalyses.record(for: episodeID)?.state == .completed,
              let transcriptDocument = try? await transcriptions.loadDocument(for: episodeID),
              let analysisDocument = try? await adAnalyses.loadDocument(for: episodeID, transcript: transcriptDocument),
              await adAnalyses.isCurrentAnalysisDocumentOffCaller(analysisDocument, for: transcriptDocument)
        else {
            return nil
        }

        return (analysisDocument, transcriptDocument.audioDuration, transcriptDocument.sourceFileSHA256)
    }

    private func zoneTiers(for loaded: LoadedAnalysis) -> EpisodeAdAnalysisZoneTiers {
        EpisodeAdAnalysisZoneMapper.zoneTiers(
            for: loaded.document,
            duration: loaded.duration,
            customAutoSkipID: analysisKeys.customAutoSkipID
        )
    }

    private func isPlaybackAligned(episodeID: String, sourceSHA256: String) -> Bool {
        TranscriptSourceAlignment.resolve(
            documentSHA256: sourceSHA256,
            trustedDownloadSHA256: downloads.completedSourceIdentity(for: episodeID)?.sha256,
            downloadFileURL: downloads.record(for: episodeID).flatMap(downloads.localFileURL(for:)),
            playerItemURL: playback.currentItemSourceIdentity?.assetURL
        ) == .verified
    }

    private func install(_ tiers: EpisodeAdAnalysisZoneTiers, forEpisodeID episodeID: String?, document: EpisodeAdAnalysisDocument? = nil) {
        let installingEpisodeID = episodeID
        playback.setSkipZones(tiers.autoSkip)
        guard playback.currentEpisode?.id.rawValue == installingEpisodeID else {
            return
        }

        displayOnlySkipZones = tiers.displayOnly
        installedEpisodeID = installingEpisodeID
        installedCustomEndpointID = document?.customEndpointID
        installedCustomAnalysis = document?.isCustomAnalysis == true
    }
}
