import Foundation
import OpenCastPlayback
import SwiftData

/// Every deletion goes through the transcription store's deletion hook, so a transcript never
/// outlives its audio without knowing.
final class DownloadCleanupCoordinator {
    private static let pauseShorteningCopyLifetime: TimeInterval = 7 * 24 * 60 * 60
    private static let maximumPauseShorteningCopyCount = 5

    private let downloads: DownloadStore
    private let transcriptions: EpisodeTranscriptionStore
    private let library: LibraryStore
    private let playback: AVFoundationPlaybackController
    private let adFreePass: EpisodeAdFreePassCoordinator
    private let settings: DownloadSettingsStore
    private let remoteJobEpisodeIDs: () -> Set<String>
    private var deferredPlayedSweepTask: Task<Void, Never>?
    private var deferredTrimTask: Task<Void, Never>?
    private var pendingTrimPodcastIDs: Set<String> = []

    init(
        downloads: DownloadStore,
        transcriptions: EpisodeTranscriptionStore,
        library: LibraryStore,
        playback: AVFoundationPlaybackController,
        adFreePass: EpisodeAdFreePassCoordinator,
        settings: DownloadSettingsStore,
        remoteJobEpisodeIDs: @escaping () -> Set<String> = { [] }
    ) {
        self.downloads = downloads
        self.transcriptions = transcriptions
        self.library = library
        self.playback = playback
        self.adFreePass = adFreePass
        self.settings = settings
        self.remoteJobEpisodeIDs = remoteJobEpisodeIDs
    }

    func deleteDownload(_ record: EpisodeDownloadRecord, modelContext: ModelContext) {
        defer { settlePauseShorteningMarks(turnedDown: true, modelContext: modelContext) }
        let localFileURL = downloads.localFileURL(for: record)
        transcriptions.handleDownloadDeletion(record, localFileURL: localFileURL, modelContext: modelContext)
        downloads.deleteDownload(record, modelContext: modelContext)
    }

    func deleteDownloads(_ records: [EpisodeDownloadRecord], modelContext: ModelContext) {
        deleteDownloads(records, turnedDown: true, modelContext: modelContext)
    }

    private func deleteDownloads(
        _ records: [EpisodeDownloadRecord],
        turnedDown: Bool,
        modelContext: ModelContext
    ) {
        defer { settlePauseShorteningMarks(turnedDown: turnedDown, modelContext: modelContext) }
        handleTranscriptionCleanup(forDeletedDownloads: records, modelContext: modelContext)
        downloads.deleteDownloads(records, modelContext: modelContext)
    }

    func deleteAllDownloads(modelContext: ModelContext) {
        defer { settlePauseShorteningMarks(turnedDown: true, modelContext: modelContext) }
        transcriptions.handleAllDownloadsDeleted(modelContext: modelContext)
        downloads.deleteAllDownloads(modelContext: modelContext)
    }

    func deleteCompletedDownloads(forPodcastID podcastID: String, modelContext: ModelContext) throws {
        defer { settlePauseShorteningMarks(turnedDown: true, modelContext: modelContext) }
        let completedRecords = downloads.records.filter {
            $0.podcastID == podcastID && $0.state == .completed
        }
        handleTranscriptionCleanup(forDeletedDownloads: completedRecords, modelContext: modelContext)
        try downloads.deleteDownloadsThrowing(completedRecords, modelContext: modelContext)
    }

    func deleteDownloads(forPodcastID podcastID: String, modelContext: ModelContext) throws {
        defer { settlePauseShorteningMarks(turnedDown: true, modelContext: modelContext) }
        let records = downloads.records.filter { $0.podcastID == podcastID }
        handleTranscriptionCleanup(forDeletedDownloads: records, modelContext: modelContext)
        try downloads.deleteDownloads(forPodcastID: podcastID, modelContext: modelContext)
    }

    func settlePauseShorteningMarks(turnedDown: Bool, modelContext: ModelContext) {
        let changes = settings.pauseShorteningDownloadMarks
            .filter { $0.value.state == .made && downloads.record(for: $0.key) == nil }
            .mapValues { mark in
                turnedDown ? PauseShorteningDownloadMark(state: .cancelled, podcastID: mark.podcastID) : nil
            }
        settings.updatePauseShorteningDownloadMarks(changes, modelContext: modelContext)
    }

    func sweepPlayedDownloadsIfEnabled(modelContext: ModelContext) {
        let sweepsEveryDownload = downloads.autoDeletesPlayedDownloads
        guard sweepsEveryDownload || !settings.pauseShorteningDownloadMarks.isEmpty else {
            return
        }

        let remoteJobEpisodeIDs = remoteJobEpisodeIDs()
        lazy var abandonedEpisodeIDs = abandonedPauseShorteningEpisodeIDs()
        let removableRecords = downloads.records.filter { record in
            guard isMadeForPauseShortening(record) else {
                return sweepsEveryDownload
                    && isRemovablePlayedDownload(record, remoteJobEpisodeIDs: remoteJobEpisodeIDs)
            }
            return (isPlayed(record) || abandonedEpisodeIDs.contains(record.episodeID))
                && !isInUse(record, remoteJobEpisodeIDs: remoteJobEpisodeIDs)
        }
        deleteDownloads(removableRecords, turnedDown: false, modelContext: modelContext)
    }

    /// The sweep's file I/O and saves must not land in the tap-to-audio turn; one main-actor turn
    /// later is soon enough.
    func deferPlayedSweep(modelContext: ModelContext) {
        guard deferredPlayedSweepTask == nil else {
            return
        }

        deferredPlayedSweepTask = Task { [weak self] in
            guard let self else {
                return
            }
            deferredPlayedSweepTask = nil
            sweepPlayedDownloadsIfEnabled(modelContext: modelContext)
        }
    }

    func deletePlayedDownloads(modelContext: ModelContext) {
        let remoteJobEpisodeIDs = remoteJobEpisodeIDs()
        let eligibleRecords = downloads.records.filter {
            isRemovablePlayedDownload($0, remoteJobEpisodeIDs: remoteJobEpisodeIDs)
        }
        deleteDownloads(eligibleRecords, modelContext: modelContext)
    }

    /// Reads only observable state, so a view's count follows protection as it changes.
    func removablePlayedDownloadCount() -> Int {
        let remoteJobEpisodeIDs = remoteJobEpisodeIDs()
        return downloads.records.count {
            isRemovablePlayedDownload($0, remoteJobEpisodeIDs: remoteJobEpisodeIDs)
        }
    }

    func trimDownloadsToKeepLimit(forPodcastID podcastID: String, modelContext: ModelContext) {
        guard let maximumCount = settings.resolvedKeepLimit(forPodcastID: podcastID).maximumCount else {
            return
        }

        let completedRecords = downloads.records.filter {
            $0.podcastID == podcastID && $0.state == .completed && !isMadeForPauseShortening($0)
        }
        guard completedRecords.count > maximumCount else {
            return
        }

        let remoteJobEpisodeIDs = remoteJobEpisodeIDs()
        let sparesTranscriptAudio = !settings.detectsAdsInNewEpisodes(forPodcastID: podcastID)
        let excessRecords = completedRecords
            .sorted(by: Self.isMoreRecentlyCompleted)
            .dropFirst(maximumCount)
            .filter {
                !(isInUse($0, remoteJobEpisodeIDs: remoteJobEpisodeIDs)
                    || (sparesTranscriptAudio && isUnheardTranscriptAsset($0)))
            }
        deleteDownloads(Array(excessRecords), modelContext: modelContext)
    }

    func trimAllDownloadsToKeepLimits(modelContext: ModelContext) {
        let podcastIDs = Set(downloads.records.lazy.filter { $0.state == .completed }.map(\.podcastID))
        for podcastID in podcastIDs.sorted() {
            trimDownloadsToKeepLimit(forPodcastID: podcastID, modelContext: modelContext)
        }
    }

    /// The trim's deletes and saves must run outside the download store's completion commit: one
    /// main-actor turn later, coalescing completions that land in the same turn.
    func deferTrim(forPodcastID podcastID: String, modelContext: ModelContext) {
        pendingTrimPodcastIDs.insert(podcastID)
        guard deferredTrimTask == nil else {
            return
        }

        deferredTrimTask = Task { [weak self] in
            guard let self else {
                return
            }
            deferredTrimTask = nil
            let podcastIDs = pendingTrimPodcastIDs
            pendingTrimPodcastIDs.removeAll()
            for podcastID in podcastIDs.sorted() {
                trimDownloadsToKeepLimit(forPodcastID: podcastID, modelContext: modelContext)
            }
        }
    }

    private func isRemovablePlayedDownload(
        _ record: EpisodeDownloadRecord,
        remoteJobEpisodeIDs: Set<String>
    ) -> Bool {
        record.state == .completed
            && isPlayed(record)
            && !isInUse(record, remoteJobEpisodeIDs: remoteJobEpisodeIDs)
    }

    private func isPlayed(_ record: EpisodeDownloadRecord) -> Bool {
        library.progressRecord(for: record.episodeID)?.isPlayed == true
    }

    private func abandonedPauseShorteningEpisodeIDs() -> Set<String> {
        let copies = downloads.records
            .filter(isMadeForPauseShortening)
            .map { record in
                let createdAt = record.createdAt.timeIntervalSinceReferenceDate
                let progressedAt = library.progressRecord(for: record.episodeID)?
                    .updatedAt.timeIntervalSinceReferenceDate
                return (record: record, listenedAt: max(createdAt, progressedAt ?? createdAt))
            }
            .sorted { ($0.listenedAt, $0.record.episodeID) > ($1.listenedAt, $1.record.episodeID) }
        let cutoff = Date.now.timeIntervalSinceReferenceDate - Self.pauseShorteningCopyLifetime
        let abandoned = copies.enumerated().filter { rank, copy in
            (rank >= Self.maximumPauseShorteningCopyCount || copy.listenedAt < cutoff)
                && !(isUnheardTranscriptAsset(copy.record)
                    && transcriptions.hasCompletedDocument(for: copy.record.episodeID))
        }
        return Set(abandoned.map(\.element.record.episodeID))
    }

    private func isMadeForPauseShortening(_ record: EpisodeDownloadRecord) -> Bool {
        settings.pauseShorteningDownloadMarks[record.episodeID]?.state == .made
    }

    private func isInUse(
        _ record: EpisodeDownloadRecord,
        remoteJobEpisodeIDs: Set<String>
    ) -> Bool {
        if playback.currentEpisode?.id.rawValue == record.episodeID
            || transcriptions.isActivelyTranscribing(episodeID: record.episodeID)
            || transcriptions.holdsWorkReservation(forEpisodeID: record.episodeID)
            || remoteJobEpisodeIDs.contains(record.episodeID) {
            return true
        }

        switch adFreePass.queueStatus(for: record.episodeID) {
        case .queued, .running, .remoteParked:
            return true
        case .notQueued, .completed, .failed, .cloudUnavailable, .keyRequired:
            return false
        }
    }

    private func isUnheardTranscriptAsset(_ record: EpisodeDownloadRecord) -> Bool {
        TranscriptSourceAlignment.downloadMatchesTranscript(
            trustedDownloadSHA256: record.sourceFileSHA256,
            documentSHA256: transcriptions.record(for: record.episodeID)?.sourceFileSHA256 ?? ""
        ) && !isPlayed(record)
    }

    private static func isMoreRecentlyCompleted(_ lhs: EpisodeDownloadRecord, _ rhs: EpisodeDownloadRecord) -> Bool {
        let lhsCompletedAt = lhs.completedAt ?? lhs.createdAt
        let rhsCompletedAt = rhs.completedAt ?? rhs.createdAt
        if lhsCompletedAt != rhsCompletedAt {
            return lhsCompletedAt > rhsCompletedAt
        }
        let lhsPublishedAt = lhs.publishedAt ?? .distantPast
        let rhsPublishedAt = rhs.publishedAt ?? .distantPast
        if lhsPublishedAt != rhsPublishedAt {
            return lhsPublishedAt > rhsPublishedAt
        }
        return lhs.episodeID < rhs.episodeID
    }

    private func handleTranscriptionCleanup(
        forDeletedDownloads records: [EpisodeDownloadRecord],
        modelContext: ModelContext
    ) {
        for record in records {
            let localFileURL = downloads.localFileURL(for: record)
            transcriptions.handleDownloadDeletion(
                record,
                localFileURL: localFileURL,
                modelContext: modelContext
            )
        }
    }
}
