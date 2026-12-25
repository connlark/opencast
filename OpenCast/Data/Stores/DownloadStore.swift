import Foundation
import Observation
import OpenCastCore
import OpenCastPlayback
import OpenCastTranscription
import SwiftData

@Observable
final class DownloadStore {
    static let autoDeletePlayedEpisodesPreferenceKey = "downloads.autoDeletePlayedEpisodes"

    private(set) var records: [EpisodeDownloadRecord] = [] {
        didSet {
            recordsRevision &+= 1
            // Duplicate repair can leave transient twins; the first record wins.
            recordsByEpisodeID = Dictionary(
                records.map { ($0.episodeID, $0) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }
    @ObservationIgnored private var recordsByEpisodeID: [String: EpisodeDownloadRecord] = [:]
    // `record(for:)` reads this so a body that saw no record still invalidates when one appears.
    private(set) var recordsRevision = 0
    private(set) var lastErrorMessage: String?
    private(set) var autoDeletesPlayedDownloads = false
    /// Duplicate groups collapsed to one record, cumulative for this process.
    private(set) var duplicateRepairCount = 0
    private var lastErrorEpisodeID: String?
    // Kept off the record: every save re-enters the persistent-history → remote-change → reload
    // cascade, so records carry bytes only at pause, completion and failure.
    private var liveByteProgressByEpisodeID: [String: DownloadByteProgress] = [:]

    @ObservationIgnored private let downloader: any EpisodeAudioDownloading
    @ObservationIgnored private let fileStore: EpisodeDownloadFileStore
    @ObservationIgnored private var downloadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var downloadTaskTokens: [String: String] = [:]
    @ObservationIgnored private var progressiveDownloads: [String: ProgressiveMP3Download] = [:]
    @ObservationIgnored private var progressCheckpoints: [String: DownloadProgressCheckpoint] = [:]
    @ObservationIgnored private var pauseRequestedEpisodeIDs: Set<String> = []
    @ObservationIgnored private var responseMetadataByToken: [String: EpisodeDownloadResponseMetadata] = [:]
    @ObservationIgnored private let stateChanges = StoreChangeNotifier()
    @ObservationIgnored var progressiveRetryNetwork: @MainActor () async -> EpisodeDownloadResumeContext.Network? = { nil }
    @ObservationIgnored var onEpisodeStateChanged: (@MainActor (String) -> Void)?
    // Once per finished download, after its completed state is saved.
    @ObservationIgnored var onDownloadCompleted: (@MainActor (EpisodeDownloadRecord, ModelContext) -> Void)?
    @ObservationIgnored var onDownloadCancelled: (
        @MainActor (_ episodeID: String, _ podcastID: String, ModelContext) -> Void
    )?
    // Inside the identity migration, before its save.
    @ObservationIgnored var onEpisodeMigrated: (
        @MainActor (
            _ oldEpisodeID: String,
            _ newEpisodeID: String,
            _ podcastID: String,
            _ movedDownload: Bool,
            ModelContext
        ) throws -> Void
    )?
    @ObservationIgnored var afterReconcileProbesForTesting: (@MainActor () async -> Void)?

    private static let minimumProgressPublicationInterval: TimeInterval = 0.25

    init(
        downloader: any EpisodeAudioDownloading = URLSessionEpisodeAudioDownloader(),
        fileStore: EpisodeDownloadFileStore = EpisodeDownloadFileStore()
    ) {
        self.downloader = downloader
        self.fileStore = fileStore
    }

    var completedDownloadCount: Int {
        records.count { $0.state == .completed }
    }

    var completedDownloadByteCount: Int64 {
        records
            .filter { $0.state == .completed }
            .reduce(0) { $0 + max($1.bytesReceived, 0) }
    }

    var failedOrMissingRecords: [EpisodeDownloadRecord] {
        records.filter { $0.state == .failed || $0.state == .missing }
    }

    var activeDownloadCount: Int {
        records.count { $0.state == .downloading || $0.state == .paused }
    }

    func load(modelContext: ModelContext) async {
        var firstError: (any Error)?
        do {
            try await reconcile(modelContext: modelContext)
        } catch {
            firstError = error
        }
        do {
            try reload(modelContext: modelContext)
        } catch {
            firstError = firstError ?? error
        }
        do {
            autoDeletesPlayedDownloads = try storedAutoDeletePreference(modelContext: modelContext)
        } catch {
            firstError = firstError ?? error
        }

        if let firstError {
            recordFailure(firstError)
        } else {
            lastErrorMessage = nil
            lastErrorEpisodeID = nil
        }
    }

    @discardableResult
    func setAutoDeletesPlayedDownloads(
        _ isEnabled: Bool,
        modelContext: ModelContext
    ) -> Bool {
        guard autoDeletesPlayedDownloads != isEnabled else {
            return true
        }

        let previousValue = autoDeletesPlayedDownloads
        autoDeletesPlayedDownloads = isEnabled
        do {
            try LocalPreferenceRecord.upsert(
                key: Self.autoDeletePlayedEpisodesPreferenceKey,
                value: isEnabled.description,
                modelContext: modelContext
            )
            try modelContext.save()
            lastErrorMessage = nil
            return true
        } catch {
            autoDeletesPlayedDownloads = previousValue
            recordFailure(error)
            return false
        }
    }

    func record(for episodeID: String) -> EpisodeDownloadRecord? {
        _ = recordsRevision
        return recordsByEpisodeID[episodeID]
    }

    func byteProgress(for episodeID: String) -> DownloadByteProgress? {
        guard let record = record(for: episodeID) else {
            return nil
        }

        if record.state == .downloading, let live = liveByteProgressByEpisodeID[episodeID] {
            return live
        }
        return DownloadByteProgress(
            bytesReceived: max(record.bytesReceived, 0),
            bytesExpected: record.bytesExpected
        )
    }

    func lastErrorMessage(for episodeID: String) -> String? {
        guard lastErrorEpisodeID == episodeID else {
            return nil
        }

        return lastErrorMessage
    }

    /// Leaves out the duration: the record's is feed metadata, not a measurement of this file.
    func completedSourceIdentity(for episodeID: String) -> OpenCastRemoteTranscriptionSourceIdentity? {
        guard let record = record(for: episodeID),
              record.state == .completed,
              record.sourceFileSHA256.isEmpty == false,
              let fileURL = localFileURL(for: record),
              let fileSize = try? fileStore.fileSize(at: fileURL),
              fileSize == record.bytesReceived
        else {
            return nil
        }
        return OpenCastRemoteTranscriptionSourceIdentity(
            sha256: record.sourceFileSHA256,
            byteCount: record.bytesReceived,
            durationSeconds: nil,
            entityTag: record.entityTag,
            lastModified: record.lastModifiedHeader
        )
    }

    func localFileURL(for record: EpisodeDownloadRecord) -> URL? {
        guard record.state == .completed,
              let relativePath = record.localRelativePath
        else {
            return nil
        }

        return fileStore.fileURL(relativePath: relativePath)
    }

    func downloadedFileExists(for record: EpisodeDownloadRecord) -> Bool {
        guard let relativePath = record.localRelativePath else {
            return false
        }

        return fileStore.fileExists(relativePath: relativePath)
    }

    /// Resolves for any state, not only completed.
    func diagnosticsFileURL(for record: EpisodeDownloadRecord) -> URL? {
        record.localRelativePath.map(fileStore.fileURL(relativePath:))
    }

    func markDownloadedFileMissing(
        _ record: EpisodeDownloadRecord,
        modelContext: ModelContext
    ) throws {
        record.state = .missing
        record.errorMessage = EpisodeDownloadError.missingDownloadedFile.localizedDescription
        record.updatedAt = .now
        try commit(episodeID: record.episodeID, modelContext: modelContext, resort: true)
    }

    /// Take it before measuring the file, so `adoptSourceHash` can refuse a replaced file.
    func completedFileStamp(of record: EpisodeDownloadRecord) -> EpisodeDownloadFileStamp? {
        guard let fileURL = localFileURL(for: record),
              let localRelativePath = record.localRelativePath,
              let file = try? fileStore.sizeAndModificationDate(at: fileURL)
        else {
            return nil
        }
        return EpisodeDownloadFileStamp(
            localRelativePath: localRelativePath,
            completedAt: record.completedAt,
            byteCount: file.size,
            modificationDate: file.modificationDate
        )
    }

    /// The hash spans a suspension, so this writes only while the record and its file are still
    /// the ones `measuredFile` stamped; a replacement of the same size is refused too.
    @discardableResult
    func adoptSourceHash(
        _ sha256: String,
        byteCount: Int64,
        measuredFile: EpisodeDownloadFileStamp,
        for episodeID: String,
        modelContext: ModelContext
    ) throws -> Bool {
        guard !sha256.isEmpty,
              measuredFile.byteCount == byteCount,
              let record = try fetchRecord(episodeID: episodeID, modelContext: modelContext),
              record.state == .completed,
              record.sourceFileSHA256.isEmpty,
              record.bytesReceived == byteCount,
              completedFileStamp(of: record) == measuredFile
        else {
            return false
        }
        record.sourceFileSHA256 = sha256
        record.updatedAt = .now
        try commit(episodeID: episodeID, modelContext: modelContext)
        return true
    }

    func isPublishing(to progressiveDownload: ProgressiveMP3Download) -> Bool {
        progressiveDownloads.values.contains { $0 === progressiveDownload }
    }

    /// On `false` the reason is in `lastErrorMessage(for:)` until a later start clears it.
    @discardableResult
    func startDownload(
        for episode: EpisodeListItemSnapshot,
        progressiveDownload: ProgressiveMP3Download? = nil,
        modelContext: ModelContext
    ) -> Bool {
        if let progressiveDownload,
           record(for: episode.episodeID) != nil || episode.audioURL.flatMap(URL.init(string:)) != progressiveDownload.sourceURL {
            progressiveDownload.invalidate()
        }
        do {
            if let record = record(for: episode.episodeID),
               record.state == .paused || record.state == .failed {
                applyDisplayMetadata(from: episode, to: record)
                if try resumePreservedPartialIfAvailable(record, modelContext: modelContext) {
                    // A resume setup failure leaves the record paused or failed.
                    return record.state == .downloading
                }
            }

            guard let audioURLString = episode.audioURL,
                  let sourceURL = URL(string: audioURLString)
            else {
                try markSetupFailure(
                    episode: episode,
                    message: EpisodeDownloadError.invalidAudioURL.localizedDescription,
                    modelContext: modelContext
                )
                return false
            }

            let record = try startDownload(
                episodeID: episode.episodeID,
                podcastID: episode.podcastID,
                sourceAudioURL: sourceURL.absoluteString,
                progressiveDownload: progressiveDownload,
                modelContext: modelContext
            )
            applyDisplayMetadata(from: episode, to: record)
            try commit(episodeID: episode.episodeID, modelContext: modelContext, resort: true)
            lastErrorMessage = nil
            lastErrorEpisodeID = nil
            return true
        } catch {
            recordFailure(error, episodeID: episode.episodeID)
            return false
        }
    }

    func pauseDownload(episodeID: String, modelContext: ModelContext) {
        guard record(for: episodeID)?.state == .downloading,
              let task = downloadTasks[episodeID]
        else {
            return
        }

        pauseRequestedEpisodeIDs.insert(episodeID)
        task.cancel()
    }

    func resumeDownload(episodeID: String, modelContext: ModelContext) {
        guard let record = record(for: episodeID), record.state == .paused else {
            return
        }

        if record.bytesReceived == 0 {
            retryDownload(record, modelContext: modelContext)
            return
        }

        guard let sourceURL = URL(string: record.sourceAudioURL) else {
            markResumeFailure(
                record,
                error: EpisodeDownloadError.invalidAudioURL,
                modelContext: modelContext
            )
            return
        }

        var resumableTemporaryURL: URL?
        do {
            let token = UUID().uuidString
            try fileStore.prepareDownloadsDirectory()
            let temporaryURL = try fileStore.movePausedPartialToTemporaryFile(
                episodeID: episodeID,
                token: token
            )
            resumableTemporaryURL = temporaryURL
            let offset = try fileStore.fileSize(at: temporaryURL)
            guard offset > 0 else {
                try? fileStore.removeItemIfPresent(at: temporaryURL)
                throw EpisodeDownloadError.interrupted
            }

            let relativePath = record.localRelativePath
                ?? fileStore.relativePath(episodeID: episodeID, sourceAudioURL: sourceURL)
            pauseRequestedEpisodeIDs.remove(episodeID)
            progressCheckpoints[episodeID] = DownloadProgressCheckpoint(
                bytesReceived: offset,
                bytesExpected: record.bytesExpected,
                publishedAt: .now
            )
            liveByteProgressByEpisodeID[episodeID] = DownloadByteProgress(
                bytesReceived: offset,
                bytesExpected: record.bytesExpected
            )
            record.localRelativePath = relativePath
            record.state = .downloading
            record.bytesReceived = offset
            record.sourceFileSHA256 = ""
            record.errorMessage = nil
            record.updatedAt = .now
            try commit(episodeID: episodeID, modelContext: modelContext, resort: true)

            downloadTaskTokens[episodeID] = token
            downloadTasks[episodeID] = makeDownloadTask(
                episodeID: episodeID,
                token: token,
                sourceURL: sourceURL,
                temporaryURL: temporaryURL,
                relativePath: relativePath,
                resume: EpisodeDownloadResumeContext(
                    offset: offset,
                    entityTag: record.entityTag,
                    lastModified: record.lastModifiedHeader
                ),
                modelContext: modelContext
            )
            lastErrorMessage = nil
            lastErrorEpisodeID = nil
        } catch {
            preservePausedDownloadAfterResumeSetupFailure(
                record,
                temporaryURL: resumableTemporaryURL,
                error: error,
                modelContext: modelContext
            )
        }
    }

    func retryDownload(_ record: EpisodeDownloadRecord, modelContext: ModelContext) {
        do {
            if try resumePreservedPartialIfAvailable(record, modelContext: modelContext) {
                return
            }
            guard let sourceURL = URL(string: record.sourceAudioURL) else {
                throw EpisodeDownloadError.invalidAudioURL
            }
            _ = try startDownload(
                episodeID: record.episodeID,
                podcastID: record.podcastID,
                sourceAudioURL: sourceURL.absoluteString,
                modelContext: modelContext
            )
            lastErrorMessage = nil
            lastErrorEpisodeID = nil
        } catch {
            recordFailure(error, episodeID: record.episodeID)
        }
    }

    private func resumePreservedPartialIfAvailable(
        _ record: EpisodeDownloadRecord,
        modelContext: ModelContext
    ) throws -> Bool {
        guard record.state == .paused || record.state == .failed else {
            return false
        }

        let stableURL = fileStore.pausedPartialFileURL(episodeID: record.episodeID)
        let stableSize = try fileSizeIfPresent(at: stableURL)
        let partialSize: Int64?
        if let stableSize, stableSize > 0 {
            partialSize = stableSize
        } else {
            partialSize = try fileStore.adoptNewestTemporaryPartial(episodeID: record.episodeID)
        }
        guard let partialSize, partialSize > 0 else {
            return false
        }

        record.state = .paused
        record.bytesReceived = partialSize
        if let bytesExpected = record.bytesExpected, bytesExpected < partialSize {
            record.bytesExpected = partialSize
        }
        record.errorMessage = nil
        record.updatedAt = .now
        try commit(episodeID: record.episodeID, modelContext: modelContext, resort: true)
        resumeDownload(episodeID: record.episodeID, modelContext: modelContext)
        return true
    }

    func retryAllFailedDownloads(modelContext: ModelContext) {
        let retryRecords = failedOrMissingRecords
        for record in retryRecords {
            retryDownload(record, modelContext: modelContext)
        }
    }

    func cancelDownload(episodeID: String, modelContext: ModelContext) {
        downloadTasks[episodeID]?.cancel()
        downloadTasks[episodeID] = nil
        downloadTaskTokens[episodeID] = nil
        clearTransientProgress(episodeID: episodeID)
        pauseRequestedEpisodeIDs.remove(episodeID)
        stateChanges.notify()

        var cleanupError: Error?
        do {
            try fileStore.removeTemporaryFiles(episodeID: episodeID)
        } catch {
            cleanupError = error
        }
        do {
            try fileStore.removePausedPartial(episodeID: episodeID)
        } catch {
            cleanupError = cleanupError ?? error
        }

        var cancelledPodcastID: String?
        do {
            if let record = try fetchRecords(modelContext: modelContext).first(where: { $0.episodeID == episodeID }),
               record.state == .downloading || record.state == .paused {
                cancelledPodcastID = record.podcastID
                modelContext.delete(record)
            }
            try commit(episodeID: episodeID, modelContext: modelContext)
        } catch {
            recordFailure(error, episodeID: episodeID)
            return
        }
        if let cancelledPodcastID {
            onDownloadCancelled?(episodeID, cancelledPodcastID, modelContext)
        }

        if let cleanupError {
            recordFailure(cleanupError, episodeID: episodeID)
        }
    }

    func deleteDownload(_ record: EpisodeDownloadRecord, modelContext: ModelContext) {
        do {
            try deleteDownloadThrowing(record, modelContext: modelContext)
        } catch {
            recordFailure(error, episodeID: record.episodeID)
        }
    }

    func deleteDownloads(
        _ records: [EpisodeDownloadRecord],
        modelContext: ModelContext
    ) {
        guard !records.isEmpty else {
            return
        }

        do {
            try deleteDownloadsThrowing(records, modelContext: modelContext)
        } catch {
            recordFailure(error)
        }
    }

    func deleteDownloadThrowing(
        _ record: EpisodeDownloadRecord,
        modelContext: ModelContext
    ) throws {
        try deleteDownloadsThrowing([record], modelContext: modelContext)
    }

    func deleteDownloadsThrowing(
        _ records: [EpisodeDownloadRecord],
        modelContext: ModelContext
    ) throws {
        try deleteDownloadRecords(records, modelContext: modelContext)
        lastErrorMessage = nil
        lastErrorEpisodeID = nil
    }

    func deleteAllDownloads(modelContext: ModelContext) {
        do {
            try deleteDownloadsThrowing(
                fetchRecords(modelContext: modelContext),
                modelContext: modelContext
            )
        } catch {
            recordFailure(error)
        }
    }

    func nukeAllDownloads(modelContext: ModelContext) async throws {
        for task in downloadTasks.values {
            task.cancel()
        }
        downloadTasks.removeAll()
        downloadTaskTokens.removeAll()
        progressCheckpoints.removeAll()
        pauseRequestedEpisodeIDs.removeAll()

        for record in try fetchRecords(modelContext: modelContext) {
            modelContext.delete(record)
        }
        try await Self.removeAllDownloadFiles(fileStore: fileStore)
        try modelContext.save()
        records.removeAll()
        lastErrorMessage = nil
        lastErrorEpisodeID = nil
        stateChanges.notify()
    }

    func deleteDownloads(forPodcastID podcastID: String, modelContext: ModelContext) throws {
        try deleteDownloadRecords(
            fetchRecords(forPodcastID: podcastID, modelContext: modelContext),
            modelContext: modelContext
        )
    }

    func waitForDownload(episodeID: String) async throws {
        while downloadTasks[episodeID] != nil {
            let sequence = stateChanges.sequence
            try await stateChanges.wait(after: sequence)
        }
    }

    func migrateEpisodeSidecars(
        from oldEpisodeID: String,
        to newEpisodeID: String,
        canonicalPodcastID: String,
        modelContext: ModelContext
    ) throws {
        let movedDownload = try migrateDownload(
            from: oldEpisodeID,
            to: newEpisodeID,
            canonicalPodcastID: canonicalPodcastID,
            modelContext: modelContext
        )
        try onEpisodeMigrated?(oldEpisodeID, newEpisodeID, canonicalPodcastID, movedDownload, modelContext)
    }

    /// False when there was none to move, or the new ID's own was kept.
    private func migrateDownload(
        from oldEpisodeID: String,
        to newEpisodeID: String,
        canonicalPodcastID: String,
        modelContext: ModelContext
    ) throws -> Bool {
        let migratingRecords = try fetchAllRecords(episodeID: oldEpisodeID, modelContext: modelContext)
        guard !migratingRecords.isEmpty else {
            return false
        }

        // Orphan any old-ID task before the re-key and file moves: with its token cleared, each
        // callback token-mismatches, cleans its temporary file and exits.
        downloadTasks[oldEpisodeID]?.cancel()
        downloadTasks[oldEpisodeID] = nil
        downloadTaskTokens[oldEpisodeID] = nil
        clearTransientProgress(episodeID: oldEpisodeID)
        pauseRequestedEpisodeIDs.remove(oldEpisodeID)

        let targetRecords = try fetchAllRecords(episodeID: newEpisodeID, modelContext: modelContext)
        if targetRecords.contains(where: isMigrationKeeperTarget) {
            // Record-only, so an interrupted save changes nothing on disk; the next launch's
            // unclaimed sweep collects the old audio once the deletion is durable.
            duplicateRepairCount += 1
            removeRecordsForMigration(migratingRecords, modelContext: modelContext)
            return false
        }

        if !targetRecords.isEmpty {
            duplicateRepairCount += 1
            removeRecordsForMigration(targetRecords, modelContext: modelContext)
        }
        let newRelativePath = try fileStore.migrateFiles(
            fromEpisodeID: oldEpisodeID,
            to: newEpisodeID,
            localRelativePath: migratingRecords.compactMap(\.localRelativePath).first
        )
        for record in migratingRecords {
            record.episodeID = newEpisodeID
            record.podcastID = canonicalPodcastID
            if record.localRelativePath != nil {
                record.localRelativePath = newRelativePath
            }
        }
        // The keyed index rebuilds only when `records` is reassigned, not on an in-place re-key.
        try reload(modelContext: modelContext)
        stateChanges.notify()
        return true
    }

    private func isMigrationKeeperTarget(_ record: EpisodeDownloadRecord) -> Bool {
        switch record.state {
        case .downloading, .paused:
            return true
        case .completed:
            guard let relativePath = record.localRelativePath,
                  let fileSize = try? fileStore.fileSize(relativePath: relativePath)
            else {
                return false
            }
            return fileSize > 0 && fileSize == record.bytesReceived
        case .failed, .missing:
            return false
        }
    }

    private func removeRecordsForMigration(
        _ recordsToDelete: [EpisodeDownloadRecord],
        modelContext: ModelContext
    ) {
        for record in recordsToDelete {
            modelContext.delete(record)
        }
        let deletedIdentities = Set(recordsToDelete.map(ObjectIdentifier.init))
        records.removeAll { deletedIdentities.contains(ObjectIdentifier($0)) }
        stateChanges.notify()
    }

    enum CompletedDownloadError: Error, Equatable {
        case fileMissing
        case notCompleted(state: EpisodeDownloadState, errorMessage: String?)
    }

    /// `onWaitStarted` runs at the top of every iteration, and its errors propagate unmapped.
    func ensureCompletedDownload(
        for episode: EpisodeListItemSnapshot,
        modelContext: ModelContext,
        onWaitStarted: () throws -> Void
    ) async throws -> EpisodeDownloadRecord {
        var didStartDownload = false

        while true {
            try onWaitStarted()

            guard let record = record(for: episode.episodeID) else {
                startDownload(for: episode, modelContext: modelContext)
                didStartDownload = true
                guard record(for: episode.episodeID) != nil else {
                    // A setup failure left no record and no task, so `waitForDownload` would
                    // return without suspending and the loop would spin the main actor forever.
                    throw CompletedDownloadError.notCompleted(
                        state: .failed,
                        errorMessage: lastErrorMessage(for: episode.episodeID)
                    )
                }
                try await waitForDownload(episodeID: episode.episodeID)
                continue
            }

            switch record.state {
            case .completed:
                guard downloadedFileExists(for: record) else {
                    try? markDownloadedFileMissing(record, modelContext: modelContext)
                    throw CompletedDownloadError.fileMissing
                }
                return record
            case .downloading where downloadTasks[episode.episodeID] != nil:
                try await waitForDownload(episodeID: episode.episodeID)
            case .downloading, .paused, .failed, .missing:
                // A `.downloading` record with no task never settles, and waiting on it would
                // return without suspending.
                guard !didStartDownload else {
                    throw CompletedDownloadError.notCompleted(
                        state: record.state,
                        errorMessage: record.errorMessage ?? lastErrorMessage(for: episode.episodeID)
                    )
                }
                startDownload(for: episode, modelContext: modelContext)
                didStartDownload = true
                try await waitForDownload(episodeID: episode.episodeID)
            }
        }
    }

    private func startDownload(
        episodeID: String,
        podcastID: String,
        sourceAudioURL: String,
        progressiveDownload: ProgressiveMP3Download? = nil,
        modelContext: ModelContext
    ) throws -> EpisodeDownloadRecord {
        guard let sourceURL = URL(string: sourceAudioURL) else {
            throw EpisodeDownloadError.invalidAudioURL
        }

        downloadTasks[episodeID]?.cancel()
        downloadTasks[episodeID] = nil
        downloadTaskTokens[episodeID] = nil
        pauseRequestedEpisodeIDs.remove(episodeID)
        clearTransientProgress(episodeID: episodeID)
        stateChanges.notify()

        try fileStore.prepareDownloadsDirectory()
        try fileStore.removeTemporaryFiles(episodeID: episodeID)
        try fileStore.removePausedPartial(episodeID: episodeID)

        let token = UUID().uuidString
        let relativePath = fileStore.relativePath(episodeID: episodeID, sourceAudioURL: sourceURL)
        let temporaryURL = fileStore.temporaryFileURL(episodeID: episodeID, token: token)
        try fileStore.removeItemIfPresent(at: temporaryURL)
        let record = try upsertRecord(
            episodeID: episodeID,
            podcastID: podcastID,
            sourceAudioURL: sourceURL.absoluteString,
            localRelativePath: relativePath,
            state: .downloading,
            bytesReceived: 0,
            bytesExpected: nil,
            errorMessage: nil,
            modelContext: modelContext
        )
        record.entityTag = nil
        record.lastModifiedHeader = nil
        try commit(episodeID: episodeID, modelContext: modelContext, resort: true)

        downloadTaskTokens[episodeID] = token
        if let progressiveDownload, !progressiveDownload.isInvalidated {
            progressiveDownloads[token] = progressiveDownload
        }
        downloadTasks[episodeID] = makeDownloadTask(
            episodeID: episodeID,
            token: token,
            sourceURL: sourceURL,
            temporaryURL: temporaryURL,
            relativePath: relativePath,
            resume: nil,
            modelContext: modelContext
        )
        return record
    }

    private func makeDownloadTask(
        episodeID: String,
        token: String,
        sourceURL: URL,
        temporaryURL: URL,
        relativePath: String,
        resume: EpisodeDownloadResumeContext?,
        modelContext: ModelContext
    ) -> Task<Void, Never> {
        Task { [weak self, progressiveDownload = progressiveDownloads[token]] in
            defer { progressiveDownload?.invalidate() }
            guard let self else { return }
            await withTaskCancellationHandler {
                await self.runDownload(
                    episodeID: episodeID,
                    token: token,
                    sourceURL: sourceURL,
                    temporaryURL: temporaryURL,
                    relativePath: relativePath,
                    resume: resume,
                    modelContext: modelContext
                )
            } onCancel: {
                progressiveDownload?.invalidate()
            }
        }
    }

    private func markResumeFailure(
        _ record: EpisodeDownloadRecord,
        error: Error,
        modelContext: ModelContext
    ) {
        pauseRequestedEpisodeIDs.remove(record.episodeID)
        downloadTasks[record.episodeID] = nil
        downloadTaskTokens[record.episodeID] = nil
        clearTransientProgress(episodeID: record.episodeID)
        try? fileStore.removeTemporaryFiles(episodeID: record.episodeID)
        try? fileStore.removePausedPartial(episodeID: record.episodeID)
        record.state = .failed
        record.errorMessage = error.localizedDescription
        record.updatedAt = .now
        do {
            try commit(episodeID: record.episodeID, modelContext: modelContext, resort: true)
        } catch {
            recordFailure(error, episodeID: record.episodeID)
        }
        recordFailure(error, episodeID: record.episodeID)
    }

    private func markResumeFailurePreservingPartials(
        _ record: EpisodeDownloadRecord,
        error: Error,
        modelContext: ModelContext
    ) {
        pauseRequestedEpisodeIDs.remove(record.episodeID)
        downloadTasks[record.episodeID] = nil
        downloadTaskTokens[record.episodeID] = nil
        clearTransientProgress(episodeID: record.episodeID)
        record.state = .failed
        record.errorMessage = error.localizedDescription
        record.updatedAt = .now
        do {
            try commit(episodeID: record.episodeID, modelContext: modelContext, resort: true)
        } catch {
            recordFailure(error, episodeID: record.episodeID)
        }
        recordFailure(error, episodeID: record.episodeID)
    }

    private func preservePausedDownloadAfterResumeSetupFailure(
        _ record: EpisodeDownloadRecord,
        temporaryURL: URL?,
        error: Error,
        modelContext: ModelContext
    ) {
        let stableURL = fileStore.pausedPartialFileURL(episodeID: record.episodeID)
        let resumableURL = temporaryURL ?? stableURL
        let fileSize: Int64
        do {
            guard let preservedSize = try fileSizeIfPresent(at: resumableURL),
                  preservedSize > 0
            else {
                markResumeFailure(record, error: error, modelContext: modelContext)
                return
            }
            fileSize = preservedSize
        } catch {
            markResumeFailurePreservingPartials(record, error: error, modelContext: modelContext)
            return
        }

        if resumableURL.standardizedFileURL != stableURL.standardizedFileURL {
            do {
                try fileStore.promoteTemporaryFileToPausedPartial(
                    resumableURL,
                    episodeID: record.episodeID
                )
            } catch {
                markResumeFailurePreservingPartials(record, error: error, modelContext: modelContext)
                return
            }
        }

        downloadTasks[record.episodeID] = nil
        downloadTaskTokens[record.episodeID] = nil
        pauseRequestedEpisodeIDs.remove(record.episodeID)
        clearTransientProgress(episodeID: record.episodeID)
        record.state = .paused
        record.bytesReceived = fileSize
        record.errorMessage = nil
        record.updatedAt = .now
        do {
            try commit(episodeID: record.episodeID, modelContext: modelContext, resort: true)
        } catch {
            recordFailure(error, episodeID: record.episodeID)
            return
        }
        recordFailure(error, episodeID: record.episodeID)
    }

    private func transferAudio(
        episodeID: String,
        token: String,
        sourceURL: URL,
        temporaryURL: URL,
        resume: EpisodeDownloadResumeContext?,
        modelContext: ModelContext
    ) async throws {
        var nextRequest = resume
        var reconnects = 0
        var recoveredThrough: Int64 = 0
        var retryDelay = Duration.milliseconds(250)
        var retryDeadline: ContinuousClock.Instant?
        while true {
            try Task.checkCancellation()
            do {
                try await downloader.download(
                    from: sourceURL,
                    to: temporaryURL,
                    resume: nextRequest,
                    onResponseMetadata: { [weak self] metadata in
                        self?.updateResponseMetadata(
                            episodeID: episodeID,
                            token: token,
                            metadata: metadata,
                            modelContext: modelContext
                        )
                    },
                    progress: { [weak self] bytesReceived, bytesExpected in
                        self?.updateProgress(
                            episodeID: episodeID,
                            token: token,
                            temporaryURL: temporaryURL,
                            bytesReceived: bytesReceived,
                            bytesExpected: bytesExpected
                        )
                    }
                )
                return
            } catch let error as URLError {
                guard resume == nil, reconnects < 16, error.networkUnavailableReason == nil,
                      [URLError.Code.networkConnectionLost, .timedOut, .notConnectedToInternet].contains(error.code),
                      downloadTaskTokens[episodeID] == token,
                      let source = progressiveDownloads[token],
                      let point = source.resumePoint(at: temporaryURL) else {
                    throw error
                }
                // Only a full new reader block earns another recovery window.
                if retryDeadline == nil || point.offset >= recoveredThrough + 4096 {
                    recoveredThrough = point.offset
                    retryDelay = .milliseconds(250)
                    retryDeadline = .now + ProgressiveMP3Download.recoveryTimeout
                }
                guard let deadline = retryDeadline, .now + retryDelay < deadline else { throw error }
                try await Task.sleep(for: retryDelay)
                guard !source.isInvalidated, let network = await progressiveRetryNetwork(),
                      !Task.isCancelled, .now < deadline, downloadTaskTokens[episodeID] == token,
                      let continuation = EpisodeDownloadResumeContext(
                          continuing: source, at: temporaryURL, entityTag: responseMetadataByToken[token]?.entityTag,
                          network: network
                      )
                else {
                    throw error
                }
                nextRequest = continuation
                reconnects += 1
                retryDelay = min(.seconds(8), retryDelay * 2)
            }
        }
    }

    private func runDownload(
        episodeID: String,
        token: String,
        sourceURL: URL,
        temporaryURL: URL,
        relativePath: String,
        resume: EpisodeDownloadResumeContext?,
        modelContext: ModelContext
    ) async {
        defer {
            progressiveDownloads[token] = nil
            responseMetadataByToken[token] = nil
            withCurrentToken(episodeID, token) {
                downloadTasks[episodeID] = nil
                downloadTaskTokens[episodeID] = nil
                pauseRequestedEpisodeIDs.remove(episodeID)
                stateChanges.notify()
            }
        }

        do {
            try await transferAudio(
                episodeID: episodeID,
                token: token,
                sourceURL: sourceURL,
                temporaryURL: temporaryURL,
                resume: resume,
                modelContext: modelContext
            )
            try Task.checkCancellation()
            guard withCurrentToken(episodeID, token, {}) else {
                try? fileStore.removeItemIfPresent(at: temporaryURL)
                return
            }

            let completedRelativePath = try settleCompletedRelativePath(
                episodeID: episodeID,
                token: token,
                sourceURL: sourceURL,
                temporaryURL: temporaryURL,
                relativePath: relativePath,
                modelContext: modelContext
            )
            try fileStore.moveCompletedDownload(from: temporaryURL, relativePath: completedRelativePath)
            let fileSize = try fileStore.fileSize(relativePath: completedRelativePath)
            // Hash the assembled file, so resumed partials cannot skew the identity.
            let sourceFileSHA256 = try await OpenCastSHA256.hashFileOffCaller(
                at: fileStore.fileURL(relativePath: completedRelativePath)
            )
            try Task.checkCancellation()
            try completeDownload(
                episodeID: episodeID,
                token: token,
                relativePath: completedRelativePath,
                bytesReceived: fileSize,
                sourceFileSHA256: sourceFileSHA256,
                modelContext: modelContext
            )
        } catch is CancellationError {
            handleDownloadCancellation(
                episodeID: episodeID,
                token: token,
                sourceURL: sourceURL,
                temporaryURL: temporaryURL,
                modelContext: modelContext
            )
        } catch {
            if Task.isCancelled {
                handleDownloadCancellation(
                    episodeID: episodeID,
                    token: token,
                    sourceURL: sourceURL,
                    temporaryURL: temporaryURL,
                    modelContext: modelContext
                )
                return
            }
            if resume != nil || progressiveDownloads[token]?.resumePoint(at: temporaryURL) != nil,
               preservePartialAfterResumedDownloadFailure(
                   episodeID: episodeID,
                   token: token,
                   temporaryURL: temporaryURL,
                   error: error,
                   modelContext: modelContext
               ) {
                return
            }
            try? fileStore.removeItemIfPresent(at: temporaryURL)
            failDownload(episodeID: episodeID, token: token, error: error, modelContext: modelContext)
        }
    }

    private func preservePartialAfterResumedDownloadFailure(
        episodeID: String,
        token: String,
        temporaryURL: URL,
        error: Error,
        modelContext: ModelContext
    ) -> Bool {
        guard downloadTaskTokens[episodeID] == token,
              let record = record(for: episodeID),
              record.state == .downloading
        else {
            return false
        }

        do {
            guard let temporarySize = try fileSizeIfPresent(at: temporaryURL),
                  temporarySize > 0
            else {
                return false
            }
        } catch {
            markResumeFailurePreservingPartials(record, error: error, modelContext: modelContext)
            return true
        }

        let partialSize: Int64
        do {
            partialSize = try fileStore.promoteTemporaryFileToPausedPartial(
                temporaryURL,
                episodeID: episodeID
            )
        } catch {
            markResumeFailurePreservingPartials(record, error: error, modelContext: modelContext)
            return true
        }

        guard partialSize > 0 else {
            return false
        }

        record.state = .failed
        record.bytesReceived = partialSize
        if let bytesExpected = record.bytesExpected ?? liveByteProgressByEpisodeID[episodeID]?.bytesExpected {
            record.bytesExpected = max(bytesExpected, partialSize)
        }
        record.errorMessage = error.localizedDescription
        record.updatedAt = .now
        clearTransientProgress(episodeID: episodeID)
        pauseRequestedEpisodeIDs.remove(episodeID)

        do {
            try commit(episodeID: episodeID, modelContext: modelContext, resort: true)
        } catch {
            recordFailure(error, episodeID: episodeID)
        }
        recordFailure(error, episodeID: episodeID)
        return true
    }

    private func handleDownloadCancellation(
        episodeID: String,
        token: String,
        sourceURL: URL,
        temporaryURL: URL,
        modelContext: ModelContext
    ) {
        guard downloadTaskTokens[episodeID] == token else {
            try? fileStore.removeItemIfPresent(at: temporaryURL)
            return
        }

        guard pauseRequestedEpisodeIDs.contains(episodeID) else {
            try? fileStore.removeItemIfPresent(at: temporaryURL)
            failDownload(
                episodeID: episodeID,
                token: token,
                error: EpisodeDownloadError.interrupted,
                modelContext: modelContext
            )
            return
        }

        // Read before `clearTransientProgress`: the record has no byte total mid-download.
        let knownBytesExpected = liveByteProgressByEpisodeID[episodeID]?.bytesExpected
        do {
            if let record = try fetchRecord(episodeID: episodeID, modelContext: modelContext),
               record.state == .downloading,
               let bytesExpected = record.bytesExpected ?? knownBytesExpected,
               bytesExpected > 0 {
                let temporaryFileSize = try fileStore.fileSize(at: temporaryURL)
                if temporaryFileSize == bytesExpected,
                   let relativePath = record.localRelativePath {
                    let completedRelativePath = try settleCompletedRelativePath(
                        episodeID: episodeID,
                        token: token,
                        sourceURL: sourceURL,
                        temporaryURL: temporaryURL,
                        relativePath: relativePath,
                        modelContext: modelContext
                    )
                    try fileStore.moveCompletedDownload(from: temporaryURL, relativePath: completedRelativePath)
                    try completeDownload(
                        episodeID: episodeID,
                        token: token,
                        relativePath: completedRelativePath,
                        bytesReceived: temporaryFileSize,
                        modelContext: modelContext
                    )
                    return
                }
            }

            // A pause before the first byte is still a pause, at zero bytes with no partial.
            let fileSize: Int64
            if let temporaryFileSize = try fileSizeIfPresent(at: temporaryURL), temporaryFileSize > 0 {
                fileSize = try fileStore.promoteTemporaryFileToPausedPartial(
                    temporaryURL,
                    episodeID: episodeID
                )
            } else {
                try fileStore.removeItemIfPresent(at: temporaryURL)
                try fileStore.removePausedPartial(episodeID: episodeID)
                fileSize = 0
            }
            guard let record = try fetchRecord(episodeID: episodeID, modelContext: modelContext),
                  record.state == .downloading
            else {
                try fileStore.removePausedPartial(episodeID: episodeID)
                throw EpisodeDownloadError.interrupted
            }

            record.state = .paused
            record.bytesReceived = fileSize
            if let bytesExpected = record.bytesExpected ?? knownBytesExpected {
                record.bytesExpected = max(bytesExpected, fileSize)
            }
            record.errorMessage = nil
            record.updatedAt = .now
            clearTransientProgress(episodeID: episodeID)
            pauseRequestedEpisodeIDs.remove(episodeID)
            try commit(episodeID: episodeID, modelContext: modelContext, resort: true)
            lastErrorMessage = nil
            lastErrorEpisodeID = nil
        } catch {
            try? fileStore.removeItemIfPresent(at: temporaryURL)
            try? fileStore.removePausedPartial(episodeID: episodeID)
            failDownload(episodeID: episodeID, token: token, error: error, modelContext: modelContext)
        }
    }

    /// Saves a changed name before the move, so the record never names a file that will not
    /// exist; a death after the move finalizes through launch reconciliation.
    private func settleCompletedRelativePath(
        episodeID: String,
        token: String,
        sourceURL: URL,
        temporaryURL: URL,
        relativePath: String,
        modelContext: ModelContext
    ) throws -> String {
        let settledRelativePath = fileStore.settledRelativePath(
            episodeID: episodeID,
            sourceAudioURL: sourceURL,
            responseMetadata: responseMetadataByToken[token],
            fileURL: temporaryURL
        )
        guard settledRelativePath != relativePath else {
            return relativePath
        }

        try withCurrentToken(episodeID, token) {
            guard let record = try fetchRecord(episodeID: episodeID, modelContext: modelContext),
                  record.state == .downloading
            else {
                return
            }

            record.localRelativePath = settledRelativePath
            record.updatedAt = .now
            try commit(episodeID: episodeID, modelContext: modelContext)
        }
        return settledRelativePath
    }

    private func updateResponseMetadata(
        episodeID: String,
        token: String,
        metadata: EpisodeDownloadResponseMetadata,
        modelContext: ModelContext
    ) {
        withCurrentToken(episodeID, token) {
            responseMetadataByToken[token] = metadata
        }
        do {
            try withCurrentToken(episodeID, token) {
                guard let record = try fetchRecord(episodeID: episodeID, modelContext: modelContext),
                      record.state == .downloading,
                      record.entityTag != metadata.entityTag
                        || record.lastModifiedHeader != metadata.lastModified
                else {
                    return
                }

                record.entityTag = metadata.entityTag
                record.lastModifiedHeader = metadata.lastModified
                record.updatedAt = .now
                try commit(episodeID: episodeID, modelContext: modelContext)
            }
        } catch {
            recordFailure(error, episodeID: episodeID)
        }
    }

    private func updateProgress(
        episodeID: String,
        token: String,
        temporaryURL: URL,
        bytesReceived: Int64,
        bytesExpected: Int64?
    ) {
        withCurrentToken(episodeID, token) {
            guard let record = record(for: episodeID),
                  record.state == .downloading
            else {
                return
            }

            progressiveDownloads[token]?.publish(file: temporaryURL, through: bytesReceived, expected: bytesExpected)
            let received = max(0, bytesReceived)
            // Never throttle the live value: a dropped report may be the last before a stall.
            // Only the checkpoint is paced by `shouldPublishProgress`.
            liveByteProgressByEpisodeID[episodeID] = DownloadByteProgress(
                bytesReceived: received,
                bytesExpected: bytesExpected
            )
            guard shouldPublishProgress(
                episodeID: episodeID,
                bytesReceived: received,
                bytesExpected: bytesExpected
            ) else {
                return
            }

            progressCheckpoints[episodeID] = DownloadProgressCheckpoint(
                bytesReceived: received,
                bytesExpected: bytesExpected,
                publishedAt: .now
            )
        }
    }

    private func completeDownload(
        episodeID: String,
        token: String,
        relativePath: String,
        bytesReceived: Int64,
        sourceFileSHA256: String = "",
        modelContext: ModelContext
    ) throws {
        try withCurrentToken(episodeID, token) {
            guard let record = try fetchRecord(episodeID: episodeID, modelContext: modelContext) else {
                return
            }

            record.state = .completed
            record.localRelativePath = relativePath
            record.sourceFileSHA256 = sourceFileSHA256
            record.bytesReceived = max(0, bytesReceived)
            record.bytesExpected = record.bytesExpected ?? record.bytesReceived
            record.errorMessage = nil
            record.completedAt = .now
            record.updatedAt = .now
            clearTransientProgress(episodeID: episodeID)
            try commit(
                episodeID: episodeID,
                modelContext: modelContext,
                resort: true,
                completedSource: sourceFileSHA256.isEmpty ? nil : progressiveDownloads[token]
            )
            lastErrorMessage = nil
            lastErrorEpisodeID = nil
            onDownloadCompleted?(record, modelContext)
        }
    }

    private func failDownload(
        episodeID: String,
        token: String,
        error: Error,
        modelContext: ModelContext
    ) {
        do {
            try withCurrentToken(episodeID, token) {
                guard let record = try fetchRecord(episodeID: episodeID, modelContext: modelContext) else {
                    return
                }

                record.state = .failed
                record.sourceFileSHA256 = ""
                if let live = liveByteProgressByEpisodeID[episodeID] {
                    record.bytesReceived = max(live.bytesReceived, record.bytesReceived)
                    record.bytesExpected = record.bytesExpected ?? live.bytesExpected
                }
                record.errorMessage = error.localizedDescription
                record.updatedAt = .now
                clearTransientProgress(episodeID: episodeID)
                pauseRequestedEpisodeIDs.remove(episodeID)
                try commit(episodeID: episodeID, modelContext: modelContext, resort: true)
                recordFailure(error, episodeID: episodeID)
            }
        } catch {
            recordFailure(error)
        }
    }

    private func markSetupFailure(
        episode: EpisodeListItemSnapshot,
        message: String,
        modelContext: ModelContext
    ) throws {
        downloadTasks[episode.episodeID]?.cancel()
        downloadTasks[episode.episodeID] = nil
        downloadTaskTokens[episode.episodeID] = nil
        pauseRequestedEpisodeIDs.remove(episode.episodeID)
        clearTransientProgress(episodeID: episode.episodeID)
        try fileStore.removeTemporaryFiles(episodeID: episode.episodeID)
        try fileStore.removePausedPartial(episodeID: episode.episodeID)
        let record = try upsertRecord(
            episodeID: episode.episodeID,
            podcastID: episode.podcastID,
            sourceAudioURL: episode.audioURL ?? "",
            localRelativePath: nil,
            state: .failed,
            bytesReceived: 0,
            bytesExpected: nil,
            errorMessage: message,
            modelContext: modelContext
        )
        applyDisplayMetadata(from: episode, to: record)
        try commit(episodeID: episode.episodeID, modelContext: modelContext, resort: true)
        lastErrorMessage = message
        lastErrorEpisodeID = episode.episodeID
    }

    private func applyDisplayMetadata(
        from episode: EpisodeListItemSnapshot,
        to record: EpisodeDownloadRecord
    ) {
        record.episodeTitle = episode.title
        record.podcastTitle = episode.podcastTitle
        record.artworkURLString = episode.artworkURL
        record.duration = episode.duration
        record.publishedAt = episode.publishedAt
    }

    /// Saves the deletions before touching any file, so a failed save unlinks nothing; audio a
    /// failed removal leaves behind goes in the next launch's unclaimed-file sweep.
    private func deleteDownloadRecords(
        _ recordsToDelete: [EpisodeDownloadRecord],
        modelContext: ModelContext
    ) throws {
        guard !recordsToDelete.isEmpty else {
            return
        }

        let cleanups = recordsToDelete.map(detachDownloadBookkeeping(for:))
        for record in recordsToDelete {
            modelContext.delete(record)
        }
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            try? reload(modelContext: modelContext)
            stateChanges.notify()
            throw error
        }

        var firstError: (any Error)?
        // An identity migration can leave two records naming one file. Nil: the survivors are unknown.
        var survivingRelativePaths: Set<String>?
        do {
            try reload(modelContext: modelContext)
            survivingRelativePaths = Set(records.compactMap(\.localRelativePath))
        } catch {
            firstError = error
        }
        stateChanges.notify()

        for cleanup in cleanups {
            do {
                try fileStore.removeTemporaryFiles(episodeID: cleanup.episodeID)
                try fileStore.removePausedPartial(episodeID: cleanup.episodeID)
                if let relativePath = cleanup.localRelativePath,
                   survivingRelativePaths?.contains(relativePath) == false {
                    try fileStore.removeFile(relativePath: relativePath)
                }
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError {
            throw firstError
        }
    }

    private struct DownloadFileCleanup {
        let episodeID: String
        let localRelativePath: String?
    }

    private func detachDownloadBookkeeping(
        for record: EpisodeDownloadRecord
    ) -> DownloadFileCleanup {
        downloadTasks[record.episodeID]?.cancel()
        downloadTasks[record.episodeID] = nil
        downloadTaskTokens[record.episodeID] = nil
        clearTransientProgress(episodeID: record.episodeID)
        pauseRequestedEpisodeIDs.remove(record.episodeID)
        return DownloadFileCleanup(
            episodeID: record.episodeID,
            localRelativePath: record.localRelativePath
        )
    }

    // File probes run off the main actor; each verdict applies only if its record still has the
    // probed state, since actor reentrancy across the hop can change it.
    private func reconcile(modelContext: ModelContext) async throws {
        var fetchedRecords = try fetchRecords(modelContext: modelContext)
        var changed = false

        let repairOutcome = await repairDuplicateRecordGroups(
            fetchedRecords,
            modelContext: modelContext
        )
        fetchedRecords = repairOutcome.records
        if repairOutcome.repairedGroupCount > 0 {
            duplicateRepairCount += repairOutcome.repairedGroupCount
            changed = true
        }

        let inputs = fetchedRecords.map { record in
            ReconcileFileInput(
                episodeID: record.episodeID,
                state: record.state,
                localRelativePath: record.localRelativePath,
                bytesReceived: record.bytesReceived,
                sourceFileSHA256: record.sourceFileSHA256
            )
        }
        // A completed record can be replaced by a fresh download while the
        // probes run; its verdicts apply only if it is still the record that
        // was probed.
        let completedSnapshots = Dictionary(
            fetchedRecords.filter { $0.state == .completed }.map {
                (ObjectIdentifier($0), DownloadRepairRecordSnapshot($0))
            },
            uniquingKeysWith: { first, _ in first }
        )
        var claimedRelativePaths = fetchedRecords.compactMap(\.localRelativePath)
        let claimedEpisodeIDs = fetchedRecords.map(\.episodeID)
        let outcomes = try await Self.reconcileFileOutcomes(
            inputs: inputs,
            claimedRelativePaths: Set(claimedRelativePaths),
            fileStore: fileStore
        )
        await afterReconcileProbesForTesting?()

        var relocationError: (any Error)?
        for record in fetchedRecords {
            guard let outcome = outcomes[record.episodeID] else {
                continue
            }
            let isProbedCompletedRecord = completedSnapshots[ObjectIdentifier(record)]?.matches(record) == true
            switch outcome {
            case .finalizeCompleted(let size):
                guard record.state == .downloading else { continue }
                // Completion moves the file before saving `.completed`; recover a death in between.
                record.state = .completed
                record.bytesReceived = size
                record.bytesExpected = size
                record.errorMessage = nil
                record.completedAt = .now
                record.updatedAt = .now
                changed = true
            case .pauseWithBytes(let resumableByteCount):
                guard record.state == .downloading else { continue }
                record.state = .paused
                record.bytesReceived = resumableByteCount
                if let bytesExpected = record.bytesExpected, bytesExpected < resumableByteCount {
                    record.bytesExpected = resumableByteCount
                }
                record.errorMessage = nil
                record.updatedAt = .now
                changed = true
            case .failInterrupted:
                guard record.state == .downloading else { continue }
                record.state = .failed
                record.errorMessage = EpisodeDownloadError.interrupted.localizedDescription
                record.updatedAt = .now
                changed = true
            case .refreshPausedBytes(let partialSize):
                guard record.state == .paused else { continue }
                var pausedRecordChanged = false
                if record.bytesReceived != partialSize {
                    record.bytesReceived = partialSize
                    pausedRecordChanged = true
                }
                if let bytesExpected = record.bytesExpected, bytesExpected < partialSize {
                    record.bytesExpected = partialSize
                    pausedRecordChanged = true
                }
                if record.errorMessage != nil {
                    record.errorMessage = nil
                    pausedRecordChanged = true
                }
                if pausedRecordChanged {
                    record.updatedAt = .now
                    changed = true
                }
            case .failPausedInterrupted:
                guard record.state == .paused else { continue }
                record.state = .failed
                record.bytesReceived = 0
                record.errorMessage = EpisodeDownloadError.interrupted.localizedDescription
                record.updatedAt = .now
                changed = true
            case .markMissing:
                guard isProbedCompletedRecord else { continue }
                record.state = .missing
                record.sourceFileSHA256 = ""
                record.errorMessage = EpisodeDownloadError.missingDownloadedFile.localizedDescription
                record.updatedAt = .now
                changed = true
            case .refreshCompletedSize(let fileSize):
                guard isProbedCompletedRecord else { continue }
                if record.bytesReceived != fileSize {
                    // The hash belongs to the old count; kept, it would make the drifted file
                    // read as trusted.
                    record.bytesReceived = fileSize
                    record.sourceFileSHA256 = ""
                    record.updatedAt = .now
                    changed = true
                }
            case .relocateCompleted(let fromPath, let relativePath, let size):
                guard isProbedCompletedRecord else { continue }
                // A rename keeps the hash valid; a corrected size means the content drifted, so it
                // goes. A death before the save leaves the record on a vanished path, which the
                // next launch's sibling probe re-points.
                if fileStore.fileExists(relativePath: fromPath) {
                    do {
                        try fileStore.moveCompletedDownload(
                            from: fileStore.fileURL(relativePath: fromPath),
                            relativePath: relativePath
                        )
                    } catch {
                        relocationError = relocationError ?? error
                        continue
                    }
                }
                record.localRelativePath = relativePath
                if record.bytesReceived != size {
                    record.bytesReceived = size
                    record.sourceFileSHA256 = ""
                }
                record.updatedAt = .now
                claimedRelativePaths.append(relativePath)
                changed = true
            }
        }

        if changed {
            try modelContext.save()
        }

        try await Self.removeUnclaimedFiles(
            claimedRelativePaths: claimedRelativePaths,
            claimedEpisodeIDs: claimedEpisodeIDs,
            fileStore: fileStore
        )
        if let relocationError {
            throw relocationError
        }
    }

    private struct ReconcileFileInput: Sendable {
        let episodeID: String
        let state: EpisodeDownloadState
        let localRelativePath: String?
        let bytesReceived: Int64
        let sourceFileSHA256: String
    }

    private enum ReconcileFileOutcome: Sendable {
        case finalizeCompleted(size: Int64)
        case pauseWithBytes(Int64)
        case failInterrupted
        case refreshPausedBytes(Int64)
        case failPausedInterrupted
        case markMissing
        case refreshCompletedSize(Int64)
        case relocateCompleted(fromPath: String, relativePath: String, size: Int64)
    }

    @concurrent
    private static func reconcileFileOutcomes(
        inputs: [ReconcileFileInput],
        claimedRelativePaths: Set<String>,
        fileStore: EpisodeDownloadFileStore
    ) async throws -> [String: ReconcileFileOutcome] {
        var outcomes: [String: ReconcileFileOutcome] = [:]
        // Relocation targets join the claims as they are chosen, so two
        // records whose lossy stems collide can never pick the same file.
        var reservedRelativePaths = claimedRelativePaths
        for input in inputs {
            switch input.state {
            case .downloading:
                if let relativePath = input.localRelativePath,
                   fileStore.fileExists(relativePath: relativePath) {
                    let completedSize = try fileStore.fileSize(relativePath: relativePath)
                    if completedSize > 0 {
                        outcomes[input.episodeID] = .finalizeCompleted(size: completedSize)
                        continue
                    }
                }
                let adoptedByteCount = try fileStore.adoptNewestTemporaryPartial(episodeID: input.episodeID)
                let resumableByteCount = try adoptedByteCount ?? fileSizeIfPresent(
                    at: fileStore.pausedPartialFileURL(episodeID: input.episodeID),
                    fileStore: fileStore
                )
                if let resumableByteCount, resumableByteCount > 0 {
                    outcomes[input.episodeID] = .pauseWithBytes(resumableByteCount)
                } else {
                    try fileStore.removePausedPartial(episodeID: input.episodeID)
                    outcomes[input.episodeID] = .failInterrupted
                }
            case .paused:
                let partialURL = fileStore.pausedPartialFileURL(episodeID: input.episodeID)
                let stablePartialSize = try fileSizeIfPresent(at: partialURL, fileStore: fileStore)
                let partialSize: Int64?
                if let stablePartialSize, stablePartialSize > 0 {
                    partialSize = stablePartialSize
                } else {
                    // Resume moves the partial to a token file before saving `.downloading`;
                    // adopt it so a death in between keeps the bytes.
                    partialSize = try fileStore.adoptNewestTemporaryPartial(
                        episodeID: input.episodeID
                    )
                }
                if let partialSize, partialSize > 0 {
                    outcomes[input.episodeID] = .refreshPausedBytes(partialSize)
                } else {
                    try fileStore.removePausedPartial(episodeID: input.episodeID)
                    // A record paused at zero never had a partial; it stays
                    // paused. One that had bytes and lost them cannot resume.
                    if input.bytesReceived > 0 {
                        outcomes[input.episodeID] = .failPausedInterrupted
                    }
                }
            case .completed:
                guard let relativePath = input.localRelativePath else {
                    outcomes[input.episodeID] = .markMissing
                    continue
                }
                guard fileStore.fileExists(relativePath: relativePath) else {
                    if let siblingRelativePath = fileStore.completedSiblingRelativePath(
                        episodeID: input.episodeID,
                        expectedSize: input.bytesReceived,
                        expectedSHA256: input.sourceFileSHA256,
                        excluding: reservedRelativePaths
                    ) {
                        reservedRelativePaths.insert(siblingRelativePath)
                        outcomes[input.episodeID] = .relocateCompleted(
                            fromPath: relativePath,
                            relativePath: siblingRelativePath,
                            size: input.bytesReceived
                        )
                    } else {
                        outcomes[input.episodeID] = .markMissing
                    }
                    continue
                }
                let fileSize = try fileStore.fileSize(relativePath: relativePath)
                // Downloads named before their bytes were sniffed (`.audio`,
                // `.php`) cannot open in AVFoundation; rename once the bytes
                // classify, unless another record holds the name.
                if fileStore.needsExtensionRepair(relativePath: relativePath),
                   let format = EpisodeDownloadAudioFormat.sniff(
                       fileAt: fileStore.fileURL(relativePath: relativePath)
                   ) {
                    let repairedRelativePath = fileStore.relativePath(
                        episodeID: input.episodeID,
                        extension: format.fileExtension
                    )
                    if !reservedRelativePaths.contains(repairedRelativePath) {
                        reservedRelativePaths.insert(repairedRelativePath)
                        outcomes[input.episodeID] = .relocateCompleted(
                            fromPath: relativePath,
                            relativePath: repairedRelativePath,
                            size: fileSize
                        )
                        continue
                    }
                }
                outcomes[input.episodeID] = .refreshCompletedSize(fileSize)
            case .failed, .missing:
                break
            }
        }
        return outcomes
    }

    @concurrent
    private static func removeUnclaimedFiles(
        claimedRelativePaths: [String],
        claimedEpisodeIDs: [String],
        fileStore: EpisodeDownloadFileStore
    ) async throws {
        try fileStore.removeUnclaimedFiles(
            claimedRelativePaths: claimedRelativePaths,
            claimedEpisodeIDs: claimedEpisodeIDs
        )
    }

    @concurrent
    private static func removeAllDownloadFiles(
        fileStore: EpisodeDownloadFileStore
    ) async throws {
        try fileStore.removeAllDownloads()
    }

    private func fileSizeIfPresent(at url: URL) throws -> Int64? {
        try Self.fileSizeIfPresent(at: url, fileStore: fileStore)
    }

    nonisolated private static func fileSizeIfPresent(
        at url: URL,
        fileStore: EpisodeDownloadFileStore
    ) throws -> Int64? {
        do {
            return try fileStore.fileSize(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile
            || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// Record-only: losers' files are swept as unclaimed once the save is durable. Hashing runs
    /// off the main actor, so a group that changed meanwhile waits for the next launch.
    private func repairDuplicateRecordGroups(
        _ fetchedRecords: [EpisodeDownloadRecord],
        modelContext: ModelContext
    ) async -> (records: [EpisodeDownloadRecord], repairedGroupCount: Int) {
        var groupsByEpisodeID: [String: [EpisodeDownloadRecord]] = [:]
        for record in fetchedRecords {
            groupsByEpisodeID[record.episodeID, default: []].append(record)
        }
        let duplicateGroups = groupsByEpisodeID.values.filter { $0.count > 1 }
        guard !duplicateGroups.isEmpty else {
            return (fetchedRecords, 0)
        }

        var snapshots: [ObjectIdentifier: DownloadRepairRecordSnapshot] = [:]
        var sizedRelativePaths: Set<String> = []
        var hashedRelativePaths: Set<String> = []
        for record in duplicateGroups.joined() {
            snapshots[ObjectIdentifier(record)] = DownloadRepairRecordSnapshot(record)
            guard record.state == .completed, let relativePath = record.localRelativePath else {
                continue
            }
            sizedRelativePaths.insert(relativePath)
            if !record.sourceFileSHA256.isEmpty {
                hashedRelativePaths.insert(relativePath)
            }
        }
        let probes = await Self.repairFileProbes(
            sizedRelativePaths: sizedRelativePaths,
            hashedRelativePaths: hashedRelativePaths,
            fileStore: fileStore
        )

        let subscribedFeedURLs = EpisodeSidecarRepair.subscribedFeedURLs(modelContext: modelContext)
        var repairedGroupCount = 0
        var removedIdentities = Set<ObjectIdentifier>()
        for group in duplicateGroups {
            guard group.allSatisfy({ snapshots[ObjectIdentifier($0)]?.matches($0) == true }) else {
                continue
            }
            let ordered = group
                .map { record in
                    (record: record, verdict: assessForRepair(record, probes: probes))
                }
                .sorted { lhs, rhs in
                    if lhs.verdict.score != rhs.verdict.score {
                        return lhs.verdict.score > rhs.verdict.score
                    }
                    if lhs.record.updatedAt != rhs.record.updatedAt {
                        return lhs.record.updatedAt > rhs.record.updatedAt
                    }
                    if lhs.record.createdAt != rhs.record.createdAt {
                        return lhs.record.createdAt > rhs.record.createdAt
                    }
                    return EpisodeSidecarRepair.stableOrderingKey(lhs.record)
                        < EpisodeSidecarRepair.stableOrderingKey(rhs.record)
                }
            guard let winner = ordered.first else {
                continue
            }

            applyRepairOutcome(winner.verdict, to: winner.record)
            if let podcastID = EpisodeSidecarRepair.preferredPodcastID(
                orderedCandidates: ordered.map(\.record.podcastID),
                subscribedFeedURLs: subscribedFeedURLs
            ), winner.record.podcastID != podcastID {
                winner.record.podcastID = podcastID
                winner.record.updatedAt = .now
            }
            for loser in ordered.dropFirst() {
                modelContext.delete(loser.record)
                removedIdentities.insert(ObjectIdentifier(loser.record))
            }
            repairedGroupCount += 1
        }

        let survivingRecords = fetchedRecords.filter {
            !removedIdentities.contains(ObjectIdentifier($0))
        }
        return (survivingRecords, repairedGroupCount)
    }

    private struct DownloadRepairRecordSnapshot {
        let state: EpisodeDownloadState
        let localRelativePath: String?
        let sourceFileSHA256: String
        let bytesReceived: Int64

        init(_ record: EpisodeDownloadRecord) {
            state = record.state
            localRelativePath = record.localRelativePath
            sourceFileSHA256 = record.sourceFileSHA256
            bytesReceived = record.bytesReceived
        }

        func matches(_ record: EpisodeDownloadRecord) -> Bool {
            state == record.state
                && localRelativePath == record.localRelativePath
                && sourceFileSHA256 == record.sourceFileSHA256
                && bytesReceived == record.bytesReceived
        }
    }

    private struct DownloadRepairFileProbe: Sendable {
        let fileSize: Int64?
        let sha256: String?
    }

    @concurrent
    private static func repairFileProbes(
        sizedRelativePaths: Set<String>,
        hashedRelativePaths: Set<String>,
        fileStore: EpisodeDownloadFileStore
    ) async -> [String: DownloadRepairFileProbe] {
        var probes: [String: DownloadRepairFileProbe] = [:]
        for relativePath in sizedRelativePaths {
            let sha256: String?
            if hashedRelativePaths.contains(relativePath) {
                sha256 = try? OpenCastSHA256.hashFile(at: fileStore.fileURL(relativePath: relativePath))
            } else {
                sha256 = nil
            }
            probes[relativePath] = DownloadRepairFileProbe(
                fileSize: try? fileStore.fileSize(relativePath: relativePath),
                sha256: sha256
            )
        }
        return probes
    }

    private enum DownloadRepairVerdict {
        case provenByHash(fileSize: Int64)
        case consistentUnhashed(fileSize: Int64)
        case unproven
        case resumable
        case dead

        var score: Int {
            switch self {
            case .provenByHash: 4
            case .consistentUnhashed: 3
            case .unproven: 2
            case .resumable: 1
            case .dead: 0
            }
        }
    }

    private func assessForRepair(
        _ record: EpisodeDownloadRecord,
        probes: [String: DownloadRepairFileProbe]
    ) -> DownloadRepairVerdict {
        switch record.state {
        case .completed:
            guard let relativePath = record.localRelativePath,
                  let fileSize = probes[relativePath]?.fileSize
            else {
                return .dead
            }
            if !record.sourceFileSHA256.isEmpty {
                return probes[relativePath]?.sha256 == record.sourceFileSHA256
                    ? .provenByHash(fileSize: fileSize)
                    : .unproven
            }
            return fileSize == record.bytesReceived
                ? .consistentUnhashed(fileSize: fileSize)
                : .unproven
        case .downloading, .paused:
            return .resumable
        case .failed, .missing:
            return .dead
        }
    }

    private func applyRepairOutcome(_ verdict: DownloadRepairVerdict, to record: EpisodeDownloadRecord) {
        switch verdict {
        case .provenByHash(let fileSize), .consistentUnhashed(let fileSize):
            if record.bytesReceived != fileSize {
                record.bytesReceived = fileSize
                record.updatedAt = .now
            }
        case .unproven:
            // The path stays, so the sweep keeps the file until a re-download replaces it.
            record.state = .missing
            record.sourceFileSHA256 = ""
            record.errorMessage = EpisodeDownloadError.invalidDownloadedRecord.localizedDescription
            record.updatedAt = .now
        case .resumable, .dead:
            break
        }
    }

    private func upsertRecord(
        episodeID: String,
        podcastID: String,
        sourceAudioURL: String,
        localRelativePath: String?,
        state: EpisodeDownloadState,
        bytesReceived: Int64,
        bytesExpected: Int64?,
        errorMessage: String?,
        modelContext: ModelContext
    ) throws -> EpisodeDownloadRecord {
        let matchingRecords = try fetchAllRecords(episodeID: episodeID, modelContext: modelContext)
        let record: EpisodeDownloadRecord
        if let existingRecord = matchingRecords.first {
            record = existingRecord
        } else {
            record = EpisodeDownloadRecord(
                episodeID: episodeID,
                podcastID: podcastID,
                sourceAudioURL: sourceAudioURL
            )
            modelContext.insert(record)
        }

        for duplicateRecord in matchingRecords.dropFirst() {
            modelContext.delete(duplicateRecord)
        }

        record.podcastID = podcastID
        record.sourceAudioURL = sourceAudioURL
        record.localRelativePath = localRelativePath
        record.state = state
        record.bytesReceived = bytesReceived
        record.bytesExpected = bytesExpected
        record.errorMessage = errorMessage
        record.updatedAt = .now
        return record
    }

    private func commit(
        episodeID: String,
        modelContext: ModelContext,
        resort: Bool = false,
        completedSource: ProgressiveMP3Download? = nil
    ) throws {
        try modelContext.save()
        if let record = try fetchStoredRecord(episodeID: episodeID, modelContext: modelContext) {
            if let completedSource, let url = localFileURL(for: record) {
                completedSource.complete(at: url, bytes: record.bytesReceived)
            }
            updateLoadedRecord(record, resort: resort)
        } else {
            removeLoadedRecord(episodeID: episodeID)
        }
    }

    @discardableResult
    private func withCurrentToken(
        _ episodeID: String,
        _ token: String,
        _ work: () throws -> Void
    ) rethrows -> Bool {
        guard downloadTaskTokens[episodeID] == token else {
            return false
        }

        try work()
        return true
    }

    private func clearTransientProgress(episodeID: String) {
        progressCheckpoints[episodeID] = nil
        liveByteProgressByEpisodeID[episodeID] = nil
    }

    private func shouldPublishProgress(
        episodeID: String,
        bytesReceived: Int64,
        bytesExpected: Int64?
    ) -> Bool {
        guard let checkpoint = progressCheckpoints[episodeID] else {
            return true
        }

        guard checkpoint.bytesReceived != bytesReceived || checkpoint.bytesExpected != bytesExpected else {
            return false
        }

        if bytesExpected.map({ bytesReceived >= $0 }) == true {
            return true
        }

        return Date.now.timeIntervalSince(checkpoint.publishedAt)
            >= Self.minimumProgressPublicationInterval
    }

    private func updateLoadedRecord(_ record: EpisodeDownloadRecord, resort: Bool = false) {
        if let index = records.firstIndex(where: { $0.episodeID == record.episodeID }) {
            records[index] = record
        } else {
            records.append(record)
        }

        if resort {
            records.sort { $0.updatedAt > $1.updatedAt }
        }
        stateChanges.notify()
        onEpisodeStateChanged?(record.episodeID)
    }

    private func removeLoadedRecord(episodeID: String) {
        records.removeAll { $0.episodeID == episodeID }
        stateChanges.notify()
        onEpisodeStateChanged?(episodeID)
    }

    private func reload(modelContext: ModelContext) throws {
        let previousEpisodeIDs = Set(records.map(\.episodeID))
        records = try fetchRecords(modelContext: modelContext)
        for episodeID in previousEpisodeIDs.union(records.map(\.episodeID)) {
            onEpisodeStateChanged?(episodeID)
        }
    }

    private func fetchRecord(
        episodeID: String,
        modelContext: ModelContext
    ) throws -> EpisodeDownloadRecord? {
        if let record = record(for: episodeID) {
            return record
        }

        return try fetchStoredRecord(episodeID: episodeID, modelContext: modelContext)
    }

    private func fetchStoredRecord(
        episodeID: String,
        modelContext: ModelContext
    ) throws -> EpisodeDownloadRecord? {
        let targetEpisodeID = episodeID
        var descriptor = FetchDescriptor<EpisodeDownloadRecord>(
            predicate: #Predicate { record in
                record.episodeID == targetEpisodeID
            },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func fetchRecords(modelContext: ModelContext) throws -> [EpisodeDownloadRecord] {
        try modelContext.fetch(
            FetchDescriptor<EpisodeDownloadRecord>(
                sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
            )
        )
    }

    private func fetchAllRecords(
        episodeID: String,
        modelContext: ModelContext
    ) throws -> [EpisodeDownloadRecord] {
        let targetEpisodeID = episodeID
        return try modelContext.fetch(
            FetchDescriptor<EpisodeDownloadRecord>(
                predicate: #Predicate { record in
                    record.episodeID == targetEpisodeID
                },
                sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
            )
        )
    }

    private func fetchRecords(
        forPodcastID podcastID: String,
        modelContext: ModelContext
    ) throws -> [EpisodeDownloadRecord] {
        let targetPodcastID = podcastID
        return try modelContext.fetch(
            FetchDescriptor<EpisodeDownloadRecord>(
                predicate: #Predicate { record in
                    record.podcastID == targetPodcastID
                },
                sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
            )
        )
    }

    private func storedAutoDeletePreference(modelContext: ModelContext) throws -> Bool {
        guard let value = try LocalPreferenceRecord.preference(
            forKey: Self.autoDeletePlayedEpisodesPreferenceKey,
            modelContext: modelContext
        )?.value else {
            return false
        }

        return Bool(value) ?? false
    }

    private func recordFailure(_ error: Error, episodeID: String? = nil) {
        lastErrorMessage = error.localizedDescription
        lastErrorEpisodeID = episodeID
        stateChanges.notify()
    }

    private struct DownloadProgressCheckpoint {
        let bytesReceived: Int64
        let bytesExpected: Int64?
        let publishedAt: Date

        init(bytesReceived: Int64, bytesExpected: Int64?, publishedAt: Date) {
            self.bytesReceived = bytesReceived
            self.bytesExpected = bytesExpected
            self.publishedAt = publishedAt
        }
    }
}

struct DownloadByteProgress: Equatable {
    var bytesReceived: Int64
    var bytesExpected: Int64?

    var fractionCompleted: Double? {
        guard let bytesExpected, bytesExpected > 0 else {
            return nil
        }
        return min(max(Double(bytesReceived) / Double(bytesExpected), 0), 1)
    }
}
