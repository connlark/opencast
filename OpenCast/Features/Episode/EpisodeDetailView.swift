import AVFoundation
import OpenCastCore
import OpenCastPlayback
import SwiftData
import SwiftUI

struct EpisodeDetailView: View {
    nonisolated static let contentSpacing = 24.0

    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.twoPaneRootClose) private var rootClose
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let episodeID: String

    @State private var showNotes: EpisodeShowNotesContent = .empty
    @State private var transcriptSnippet: String?
    @State private var loadedTextContentIdentity: TextContentIdentity?
    @State private var adSection = EpisodeAdAnalysisSectionModel()
    @State private var chaptersSection = EpisodeChaptersSummarySectionModel()
    @State private var embeddedChapters: [EpisodeChapter] = []
    /// An empty `embeddedChapters` alone cannot tell "none" from "not read yet".
    @State private var embeddedChaptersLoadedKey: String?
    @State private var publisherSection = EpisodePublisherChaptersSectionModel()
    @State private var privateNotes: [EpisodeNoteRecord] = []
    @State private var isConfirmingClearProgress = false
    @State private var isConfirmingGenerateDisclosure = false
    @State private var sheetDestination: SheetDestination?
    @State private var adDetectionModePromptEpisode: EpisodeListItemSnapshot?
    @State private var noticeGate = AnalysisKeyNoticeGate()
    @State private var generateGate = GenerateTranscriptGate()
    @State private var episodeActionErrorTitle = "Couldn’t Complete Action"
    @State private var episodeActionErrorMessage = ""
    @State private var isShowingEpisodeActionError = false
    @State private var upNextEnqueueFeedback = 0

    private var episode: EpisodeListItemSnapshot? {
        appModel.episodeSnapshot(for: episodeID)
    }

    /// `dismiss` cannot remove a stack's root, so a two-pane split's detail root clears its path.
    private func goBack() {
        if let rootClose, rootClose.route == .episodeDetail(id: episodeID) {
            rootClose.close()
        } else {
            dismiss()
        }
    }

    var body: some View {
        let episode = episode
        let progressSummary = episode.map { appModel.library.progressSummary(for: $0) }
        let progressRecord = episode.flatMap { appModel.library.progressRecord(for: $0.episodeID) }
        let adAnalysisContentIdentifier = adSection.loadKey(appModel: appModel, episodeID: episode?.episodeID)
        let transcriptAnalysisContentIdentifier = chaptersSection.loadKey(appModel: appModel, episodeID: episode?.episodeID)
        let publisherChaptersKey = publisherSection.loadKey(episode: episode)

        Group {
            if let episode {
                content(
                    episode: episode,
                    progressSummary: progressSummary,
                    adAnalysisKey: adAnalysisContentIdentifier,
                    chaptersKey: transcriptAnalysisContentIdentifier
                )
            } else {
                ContentUnavailableView {
                    Label("Episode Not Found", systemImage: "questionmark.circle")
                } actions: {
                    Button("Go Back", systemImage: "chevron.backward", action: goBack)
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let episode, let progressSummary {
                ToolbarItem(placement: .primaryAction) {
                    EpisodeUpNextToolbarButton(episode: episode, onEnqueued: confirmUpNextEnqueue)
                }
                ToolbarItem(placement: .primaryAction) {
                    EpisodeMoreMenu(
                        episode: episode,
                        isPlayed: progressSummary.isCompleted,
                        isArchived: isArchived,
                        offersClearProgress: offersClearProgress(progressRecord),
                        onClearProgress: confirmClearProgress,
                        onDetectAdsAgain: { noticeGate.run(appModel: appModel) { makeAdFree(episode) } },
                        onShowEpisodeDiagnostics: showEpisodeDiagnostics,
                        onActionError: { showEpisodeActionError($0) }
                    )
                }
            }
        }
        // Outside the toolbar so its Episode Actions menu reads the gates.
        .environment(noticeGate)
        .environment(generateGate)
        // On the page, not the toolbar button: a toolbar does not carry every modifier of its
        // items over.
        .sensoryFeedback(.success, trigger: upNextEnqueueFeedback)
        .confirmationDialog(
            "Clear progress for \(episode?.title ?? "this episode")?",
            isPresented: $isConfirmingClearProgress,
            titleVisibility: .visible
        ) {
            Button("Clear Progress", role: .destructive, action: clearProgress)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(clearProgressMessage)
        }
        .alert(episodeActionErrorTitle, isPresented: $isShowingEpisodeActionError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(episodeActionErrorMessage)
        }
        .sheet(item: remoteTranscriptionStartPreviewBinding) { request in
            RemoteTranscriptionConsumptionPreviewSheet(request: request) {
                startRemoteTranscript(request)
            }
        }
        .sheet(item: $sheetDestination) { destination in
            SheetDestinationView(destination: destination, onDismiss: dismissSheet)
        }
        .task(id: TextContentTaskKey(
            identity: TextContentIdentity(
                episodeID: episode?.episodeID,
                transcriptCompletedAt: completedTranscriptUpdatedAt(for: episode?.episodeID)
            ),
            isNowPlayingPresented: appModel.isNowPlayingPresented
        )) {
            let episode = episode
            guard !appModel.isNowPlayingPresented else {
                return
            }

            await updateTextContent(for: episode)
        }
        .task(id: adAnalysisContentIdentifier) {
            await adSection.load(appModel: appModel, episode: episode, key: adAnalysisContentIdentifier)
        }
        .task(id: EpisodeNotesFetchKey(episodeID: episodeID, revision: appModel.episodeNotes.revision(for: episodeID))) {
            privateNotes = (try? modelContext.fetch(EpisodeNoteStore.notes(for: episodeID))) ?? []
        }
        .task(id: transcriptAnalysisContentIdentifier) {
            await chaptersSection.load(appModel: appModel, episode: episode, key: transcriptAnalysisContentIdentifier)
        }
        .task(id: embeddedChaptersLoadKey) {
            let key = embeddedChaptersLoadKey
            guard let fileURL = downloadedFileURL else {
                embeddedChapters = []
                embeddedChaptersLoadedKey = key
                return
            }
            let chapters = (try? await AVAssetChapterReader.chapters(in: AVURLAsset(url: fileURL))) ?? []
            // The key changes when the download goes away or is replaced; a
            // read started for the old file must not land on the new state.
            guard !Task.isCancelled else {
                return
            }
            embeddedChapters = chapters
            embeddedChaptersLoadedKey = key
        }
        .task(id: publisherChaptersKey) {
            await publisherSection.load(appModel: appModel, episode: episode, key: publisherChaptersKey)
        }
    }

    private var downloadedFileURL: URL? {
        guard let episode, let record = appModel.downloads.record(for: episode.episodeID) else {
            return nil
        }
        return appModel.downloads.localFileURL(for: record)
    }

    private var embeddedChaptersLoadKey: String? {
        guard let episode else {
            return nil
        }
        let sha256 = appModel.downloads.completedSourceIdentity(for: episode.episodeID)?.sha256 ?? ""
        return "\(episode.episodeID)|\(downloadedFileURL?.path ?? "")|\(sha256)"
    }

    private var displayedEmbeddedChapters: [EpisodeChapter] {
        if !embeddedChapters.isEmpty {
            return embeddedChapters
        }
        guard let episode, appModel.playback.currentEpisode?.id.rawValue == episode.episodeID else {
            return []
        }
        let playing = appModel.currentEpisodeChapters
        return playing.source == .embedded ? playing.chapters : []
    }

    private func content(
        episode: EpisodeListItemSnapshot,
        progressSummary: EpisodeProgressSummary?,
        adAnalysisKey: String,
        chaptersKey: String
    ) -> some View {
        let downloadRecord = appModel.downloads.record(for: episode.episodeID)
        let transcription = appModel.transcriptions.jobState(
            for: episode.episodeID,
            downloadRecord: downloadRecord,
            modelState: appModel.transcriptionModels.state(for: .whisperTiny),
            requiresInstalledWhisperModel: appModel.generateTranscriptRequiresTinyModel(podcastID: episode.podcastID)
        )
        let analysis = adSection.jobState(forKey: adAnalysisKey)
        let hasCurrentAnalysis = adSection.hasCurrentAnalysis(forKey: adAnalysisKey, episodeID: episode.episodeID)
        let zoneTiers = adSection.zoneTiers(forKey: adAnalysisKey, episodeID: episode.episodeID)
        // No live byte progress here: the leaf sections below read it, so download ticks never
        // re-evaluate this whole column.
        let pipelineState = EpisodePipelineState.make(
            episodeID: episode.episodeID,
            queueStatus: appModel.adFreePass.queueStatus(for: episode.episodeID),
            queueSnapshot: appModel.adFreePass.queueSnapshot,
            downloadRecord: downloadRecord,
            transcription: transcription,
            unfinishedRegenerate: appModel.transcriptions.unfinishedRegenerate(for: episode.episodeID),
            analysis: analysis,
            usesTrialForFreeTier: appModel.adAnalyses.analysisProgress(for: episode.episodeID)?.isFreeTierTrial == true
        )
        let chips = EpisodeMetadataChips.make(
            publishedAt: episode.publishedAt,
            duration: episode.duration,
            progress: progressSummary,
            isDownloaded: downloadRecord?.state == .completed,
            downloadedByteCount: downloadRecord?.bytesReceived,
            playlistCount: appModel.playlists.playlistIDs(containing: episode.episodeID).count
        )

        return ScrollView {
            VStack(alignment: .leading, spacing: Self.contentSpacing) {
                EpisodeHeroHeaderView(
                    episode: episode,
                    chips: chips,
                    onPreviewResolved: updateArtworkPreview,
                    onOpenPlaylists: { openPlaylists(for: episode) }
                )
                .animation(.easeOut(duration: 0.2), value: progressSummary)

                EpisodeDetailActionBarSection(
                    episodeID: episode.episodeID,
                    downloadRecord: downloadRecord,
                    detectAdsState: EpisodeDetectAdsMenuState(
                        queueStatus: appModel.adFreePass.queueStatus(for: episode.episodeID),
                        hasCurrentCompletedAnalysis: hasCurrentAnalysis,
                        isAnalysisAttached: appModel.isAdAnalysisAttached(for: episode.episodeID)
                    ),
                    showsPauseButton: showsPauseButton(for: episode),
                    onTogglePlayback: { togglePlayback(episode) },
                    onDownload: { download(episode) },
                    onResumeDownload: { resumeDownload(episode) },
                    onCancelDownload: { cancelDownload(episode) },
                    onDeleteDownload: { deleteDownload(episode) },
                    onMakeAdFree: { noticeGate.run(appModel: appModel) { makeAdFree(episode) } }
                )

                if appModel.remoteTranscriptionPurchases.isSurfaceVisible,
                   let remoteStatus = RemoteTranscriptionStatusPresentation.make(
                       phase: appModel.remoteTranscription.store.phase(for: episode.episodeID)
                   ) {
                    RemoteTranscriptionStatusCard(
                        presentation: remoteStatus,
                        onTranscribeLocally: { transcribeLocallyAfterRemote(episode) },
                        onResume: { resumeRemoteTranscript(episode) },
                        onCancel: appModel.remoteTranscription.cancel,
                        onDismiss: { dismissRemoteOutcome(episode) }
                    )
                }

                if pipelineState != nil {
                    EpisodeDetailPipelineSection(
                        episodeID: episode.episodeID,
                        downloadRecord: downloadRecord,
                        transcription: transcription,
                        analysis: analysis
                    ) { action in
                        perform(action, episode: episode)
                    }
                }

                if case .completed(_, let isStale) = analysis {
                    EpisodeAdSpanTimelineView(
                        duration: adSection.timelineDuration(forKey: adAnalysisKey, episode: episode),
                        zoneTiers: zoneTiers,
                        isStale: isStale,
                        isDetached: !adSection.isAnalysisAttached(forKey: adAnalysisKey, episodeID: episode.episodeID)
                    )
                }

                EpisodeNotesSection(notes: privateNotes, episode: episode) { timestamp in
                    seekToTimestamp(timestamp, episode: episode)
                }

                // Chapter sources in priority order: embedded, the feed's document, generated, show
                // notes. Until the publisher load lands, the bare feed declaration suppresses
                // generation, so Generate never flickers in ahead of a slow fetch.
                if !displayedEmbeddedChapters.isEmpty {
                    EpisodeChaptersCard(chapters: displayedEmbeddedChapters, source: .embedded) { chapter in
                        seekToTimestamp(chapter.startTime, episode: episode)
                    }
                }

                let publisherChapters = publisherSection.chapters(for: episode.episodeID)
                if displayedEmbeddedChapters.isEmpty, !publisherChapters.isEmpty {
                    EpisodeChaptersCard(chapters: publisherChapters, source: .publisher) { chapter in
                        seekToTimestamp(chapter.startTime, episode: episode)
                    }
                }

                let feedSuppressesGeneration = publisherSection.suppressesGeneration(for: episode.episodeID)
                    ?? (chaptersSection.creatorChaptersURL != nil)
                let showsGeneratedCards = chaptersSection.hasCurrentAnalysis(forKey: chaptersKey, episodeID: episode.episodeID)
                    && !feedSuppressesGeneration
                let generatedChapters = showsGeneratedCards && displayedEmbeddedChapters.isEmpty
                    ? chaptersSection.analysisDocument?.chapters ?? []
                    : []
                let showNotesChapters = ShowNotesChaptersCardRule.chapters(
                    from: showNotes,
                    episodeID: episode.episodeID,
                    displaysEmbeddedChapters: !displayedEmbeddedChapters.isEmpty,
                    awaitsEmbeddedRead: downloadedFileURL != nil && embeddedChaptersLoadedKey != embeddedChaptersLoadKey,
                    publisherHasFinished: publisherSection.isFinished(forKey: publisherSection.loadKey(episode: episode)),
                    publisherHasChapters: !publisherChapters.isEmpty,
                    rendersGeneratedChapters: !generatedChapters.isEmpty,
                    awaitsGeneratedChapters: appModel.transcriptAnalyses.record(for: episode.episodeID)?.state == .completed
                        && chaptersSection.loadedKey != chaptersKey
                )
                if !showNotesChapters.isEmpty {
                    EpisodeChaptersCard(chapters: showNotesChapters, source: .showNotes) { chapter in
                        seekToTimestamp(chapter.startTime, episode: episode)
                    }
                }

                if showsGeneratedCards, let analysisDocument = chaptersSection.analysisDocument {
                    if !generatedChapters.isEmpty {
                        EpisodeChaptersCard(
                            chapters: generatedChapters.map(EpisodeChapter.init),
                            source: .generated
                        ) { chapter in
                            guard let generated = analysisDocument.chapters.first(where: { $0.id == chapter.id }) else {
                                return
                            }
                            seekToChapter(generated, episode: episode)
                        }
                    }
                    if let summary = analysisDocument.summary {
                        EpisodeGeneratedSummaryCard(summary: summary)
                    }
                }

                if case .completed(let record) = transcription, record.transcriptRelativePath != nil {
                    EpisodeTranscriptEntryCard(episodeID: episode.episodeID, snippet: transcriptSnippet)
                }

                if !showNotes.isEmpty {
                    EpisodeShowNotesView(blocks: showNotes.blocks) { seconds in
                        seekToTimestamp(seconds, episode: episode)
                    }
                    .frame(
                        maxWidth: horizontalSizeClass == .regular ? 680 : .infinity,
                        alignment: .leading
                    )
                    .frame(maxWidth: .infinity)
                }

                // The controls map a completed analysis to .ready, so without this gate Generate
                // would be offered again under the rendered cards.
                if !showsGeneratedCards,
                   let controlsPresentation = chaptersSummaryControlsPresentation(
                       for: episode,
                       key: chaptersKey,
                       feedSuppressesGeneration: feedSuppressesGeneration
                   ) {
                    EpisodeChaptersSummaryControlsCard(presentation: controlsPresentation) {
                        noticeGate.run(appModel: appModel) { generateChaptersAndSummary(episode) }
                    }
                    .confirmationDialog(
                        TranscriptAnalysisGenerateDisclosureCopy.title,
                        isPresented: $isConfirmingGenerateDisclosure,
                        titleVisibility: .visible
                    ) {
                        Button(
                            TranscriptAnalysisGenerateDisclosureCopy.confirmButtonTitle,
                            action: acknowledgeGenerateDisclosure
                        )
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(TranscriptAnalysisGenerateDisclosureCopy.confirmationBody())
                    }
                }
            }
            .padding()
            .animation(.smooth, value: pipelineState)
        }
        .adDetectionModeDialog(episode: $adDetectionModePromptEpisode)
        .generateTranscriptDialog(gate: generateGate)
        .analysisKeyNotice(gate: noticeGate)
        .background(alignment: .top) {
            EpisodeArtworkGlowBackground(preview: episode.artworkPreview)
        }
        .tabAccessoryBottomClearance(rowSpacing: Self.contentSpacing)
    }

    private func openPlaylists(for episode: EpisodeListItemSnapshot) {
        appModel.requestAddToPlaylist(episodeID: episode.episodeID)
    }

    private func togglePlayback(_ episode: EpisodeListItemSnapshot) {
        guard appModel.playback.currentEpisode?.id.rawValue == episode.episodeID else {
            play(episode)
            return
        }

        if showsPauseButton(for: episode) {
            appModel.playback.pause()
        } else {
            appModel.playback.play()
        }
    }

    private func play(_ episode: EpisodeListItemSnapshot) {
        nowPlayingProbeMark("playepisode-tap")
        runPlaybackAction {
            try appModel.playEpisode(episode, modelContext: modelContext)
        }
    }

    private func showsPauseButton(for episode: EpisodeListItemSnapshot) -> Bool {
        guard appModel.playback.currentEpisode?.id.rawValue == episode.episodeID else {
            return false
        }

        switch appModel.playback.state {
        case .loading, .buffering, .playing:
            return true
        case .idle, .paused, .failed:
            return false
        }
    }

    private func makeAdFree(_ episode: EpisodeListItemSnapshot) {
        if appModel.startAdFreePassResolvingMode(for: episode, modelContext: modelContext) {
            adDetectionModePromptEpisode = episode
        }
    }

    private func perform(_ action: EpisodePipelineAction, episode: EpisodeListItemSnapshot) {
        switch action {
        case .cancelPass:
            appModel.cancelAdFreePass(for: episode, modelContext: modelContext)
        case .cancelDownload:
            cancelDownload(episode)
        case .cancelTranscription:
            appModel.cancelEpisodeTranscription(episodeID: episode.episodeID, modelContext: modelContext)
        case .downloadModel, .resumeQueue:
            appModel.adFreePass.resumePausedQueue()
        case .resumeDownload:
            resumeDownload(episode)
        case .resumeTranscription, .retryTranscription:
            generateGate.run(episode: episode, appModel: appModel, transcribe)
        case .retryPass:
            makeAdFree(episode)
        case .retryDownload:
            download(episode)
        case .retryAnalysis:
            detectAds(episode)
        case .removeFromQueue:
            appModel.adFreePass.removePendingItem(episodeID: episode.episodeID, modelContext: modelContext)
        case .detectOnDevice:
            appModel.startAdFreePass(for: episode, modelContext: modelContext, mode: .onDevice)
        }
    }

    private func transcribe(_ episode: EpisodeListItemSnapshot) {
        guard let downloadRecord = appModel.downloads.record(for: episode.episodeID) else {
            return
        }

        appModel.transcribeDownloadedEpisode(episode, downloadRecord: downloadRecord, modelContext: modelContext)
    }

    private var remoteTranscriptionStartPreviewBinding: Binding<RemoteTranscriptionStartPreviewRequest?> {
        let store = appModel.remoteTranscription.store
        return Binding {
            RemoteTranscriptionStartPreviewRouting.presentedRequest(
                store.startPreview,
                for: episodeID
            )
        } set: { request in
            guard request == nil,
                  let presentedRequest = RemoteTranscriptionStartPreviewRouting.presentedRequest(
                    store.startPreview,
                    for: episodeID
                  )
            else {
                return
            }
            store.dismissStartPreview(ifMatching: presentedRequest)
        }
    }

    private func startRemoteTranscript(_ request: RemoteTranscriptionStartPreviewRequest) {
        switch appModel.confirmRemoteTranscriptionStart(request, modelContext: modelContext) {
        case .started:
            break
        case .unavailable(let message):
            showEpisodeActionError(message, title: "Couldn’t Start Transcription")
        }
    }

    private func showEpisodeActionError(
        _ message: String,
        title: String = "Couldn’t Detect Ads"
    ) {
        episodeActionErrorTitle = title
        episodeActionErrorMessage = message
        isShowingEpisodeActionError = true
    }

    private func transcribeLocallyAfterRemote(_ episode: EpisodeListItemSnapshot) {
        generateGate.run(episode: episode, appModel: appModel) { episode in
            appModel.remoteTranscription.store.dismissTerminalPhase(for: episode.episodeID)
            transcribe(episode)
        }
    }

    private func dismissRemoteOutcome(_ episode: EpisodeListItemSnapshot) {
        appModel.remoteTranscription.store.dismissTerminalPhase(for: episode.episodeID)
    }

    private func resumeRemoteTranscript(_ episode: EpisodeListItemSnapshot) {
        switch appModel.resumeRemoteTranscription(episode: episode, modelContext: modelContext) {
        case .started:
            break
        case .rejected(let message):
            showEpisodeActionError(message, title: "Couldn’t Resume Remote Transcription")
        }
    }

    private func detectAds(_ episode: EpisodeListItemSnapshot) {
        guard let document = adSection.transcriptDocument(
            forKey: adSection.loadKey(appModel: appModel, episodeID: episode.episodeID),
            episodeID: episode.episodeID
        ) else {
            return
        }

        appModel.analyzeEpisodeTranscript(document, modelContext: modelContext)
    }

    private func updateArtworkPreview(_ preview: ArtworkPreview) {
        guard let episode else {
            return
        }

        appModel.library.updateArtworkPreview(preview, for: episode)
    }

    private var isArchived: Bool {
        appModel.library.isArchived(episodeID: episodeID)
    }

    /// Clearing deletes the row, archive included, so an archive-only row (no position, not
    /// played) has nothing else to clear; Unarchive is its way back.
    private func offersClearProgress(_ record: EpisodeProgressRecord?) -> Bool {
        guard let record else {
            return false
        }
        return !isArchived || record.isPlayed || record.position > 0
    }

    private var clearProgressMessage: String {
        let message = "Listening position for this episode will be removed. Downloads are unchanged."
        return isArchived ? "\(message) The episode also returns to the Inbox." : message
    }

    private func confirmClearProgress() {
        isConfirmingClearProgress = true
    }

    private func confirmUpNextEnqueue() {
        upNextEnqueueFeedback += 1
    }

    private func clearProgress() {
        guard let episode else {
            return
        }

        appModel.clearEpisodeProgress(episode, modelContext: modelContext)
    }

    private func showEpisodeDiagnostics() {
        sheetDestination = .episodeDiagnostics(episodeID: episodeID)
    }

    private func dismissSheet() {
        sheetDestination = nil
    }

    private func runPlaybackAction(_ action: () throws -> Void) {
        do {
            try action()
        } catch {
            appModel.lastPlaybackError = error.localizedDescription
        }
    }

    private func download(_ episode: EpisodeListItemSnapshot) {
        appModel.downloads.startDownload(for: episode, modelContext: modelContext)
    }

    private func cancelDownload(_ episode: EpisodeListItemSnapshot) {
        appModel.downloads.cancelDownload(episodeID: episode.episodeID, modelContext: modelContext)
    }

    private func resumeDownload(_ episode: EpisodeListItemSnapshot) {
        appModel.downloads.resumeDownload(episodeID: episode.episodeID, modelContext: modelContext)
    }

    private func deleteDownload(_ episode: EpisodeListItemSnapshot) {
        guard let downloadRecord = appModel.downloads.record(for: episode.episodeID) else {
            return
        }

        appModel.deleteDownload(downloadRecord, modelContext: modelContext)
    }

    private func updateTextContent(for episode: EpisodeListItemSnapshot?) async {
        // The task key includes isNowPlayingPresented, so this re-runs on each dismissal; the
        // identity memo makes that a cache hit when nothing changed.
        let identity = TextContentIdentity(
            episodeID: episode?.episodeID,
            transcriptCompletedAt: completedTranscriptUpdatedAt(for: episode?.episodeID)
        )
        guard identity != loadedTextContentIdentity else {
            return
        }

        guard let episode else {
            showNotes = .empty
            transcriptSnippet = nil
            loadedTextContentIdentity = identity
            return
        }

        // Show notes live only in the local cache store; fetch them lazily so
        // list loads never carry them.
        let detail = await appModel.library.episodeDetail(for: episode.episodeID)
        guard !Task.isCancelled else {
            return
        }

        let resolved = await EpisodeShowNotesContent.resolving(
            episodeID: episode.episodeID,
            summaryHTML: detail?.listItem.summary ?? episode.summary,
            showNotesHTML: detail?.showNotesHTML,
            duration: episode.duration
        )
        guard !Task.isCancelled else {
            return
        }

        showNotes = resolved
        let transcriptDocument: EpisodeTranscriptDocument?
        if appModel.transcriptions.record(for: episode.episodeID)?.state == .completed {
            do {
                transcriptDocument = try await appModel.transcriptions.loadDocument(for: episode.episodeID)
            } catch is CancellationError {
                return
            } catch {
                transcriptDocument = nil
            }
        } else {
            transcriptDocument = nil
        }
        guard !Task.isCancelled else {
            return
        }
        transcriptSnippet = snippet(from: transcriptDocument)
        loadedTextContentIdentity = identity
    }

    private func chaptersSummaryControlsPresentation(
        for episode: EpisodeListItemSnapshot,
        key: String,
        feedSuppressesGeneration: Bool
    ) -> EpisodeChaptersSummaryControlsCard.Presentation? {
        guard chaptersSection.isLoaded(forKey: key, episodeID: episode.episodeID) else {
            return nil
        }
        if feedSuppressesGeneration {
            return .creatorChaptersAvailable
        }
        switch chaptersSection.jobState {
        case .running:
            return .running
        case .failed(let record, _)
            where TranscriptAnalysisFeatureFlags.chargesTranscriptionMinutes
            && record.failureKind == .insufficientSeconds:
            return .needsMinutes(chargeDescription: transcriptAnalysisNeedsMinutesDescription())
        case .failed(let record, isStale: false) where (record.failureKind == .customEndpointNeedsTest && appModel.analysisKeys.customEndpointNeedsTest)
            || record.failureKind == .localNetworkDenied || record.failureKind == .noMatchingProvider:
            return .ready(costDescription: EpisodePipelineState.analysisFailedMessage(for: record.failureKind))
        case .ready, .completed, .failed:
            return .ready(costDescription: transcriptAnalysisCostDescription())
        case .unavailable:
            return nil
        }
    }

    /// Display only: the server recomputes the charge from its own duration at reserve, so this
    /// can mis-display but never mis-charge.
    private var transcriptAnalysisChargeSeconds: Int64? {
        guard let document = chaptersSection.transcriptDocument else {
            return nil
        }
        return appModel.remoteTranscriptionPurchases
            .analysisEstimate(transcript: document)?
            .estimatedSeconds
    }

    private func transcriptAnalysisCostDescription() -> String? {
        guard TranscriptAnalysisFeatureFlags.chargesTranscriptionMinutes,
              let chargeSeconds = transcriptAnalysisChargeSeconds
        else {
            return nil
        }
        return String(
            localized: "Uses ~\(RemoteTranscriptionBalanceFormatting.hours(chargeSeconds)) of transcription time."
        )
    }

    private func transcriptAnalysisNeedsMinutesDescription() -> String {
        guard let chargeSeconds = transcriptAnalysisChargeSeconds else {
            return String(localized: "Not enough transcription time for this episode.")
        }
        return String(
            localized: "Not enough transcription time — generating needs ~\(RemoteTranscriptionBalanceFormatting.hours(chargeSeconds))."
        )
    }

    private func generateChaptersAndSummary(_ episode: EpisodeListItemSnapshot) {
        guard !appModel.presentChaptersSummaryKeyScreenIfNoRoute() else {
            return
        }
        guard appModel.transcriptAnalyses.hasAcknowledgedGenerateDisclosure else {
            isConfirmingGenerateDisclosure = true
            return
        }
        appModel.generateChaptersAndSummary(episodeID: episode.episodeID, modelContext: modelContext)
    }

    private func acknowledgeGenerateDisclosure() {
        appModel.transcriptAnalyses.acknowledgeGenerateDisclosure(modelContext: modelContext)
        guard let episode else {
            return
        }
        appModel.generateChaptersAndSummary(episodeID: episode.episodeID, modelContext: modelContext)
    }

    private func seekToChapter(
        _ chapter: EpisodeTranscriptAnalysisChapter,
        episode: EpisodeListItemSnapshot
    ) {
        guard let transcriptDocument = chaptersSection.transcriptDocument(for: episode.episodeID) else {
            return
        }

        // Chapter times are exact only against the transcribed audio asset; a dynamic enclosure
        // can be a different assembly offset by tens of seconds.
        if appModel.playback.currentEpisode?.id.rawValue == episode.episodeID {
            let downloadRecord = appModel.downloads.record(for: episode.episodeID)
            let alignment = TranscriptSourceAlignment.resolve(
                documentSHA256: transcriptDocument.sourceFileSHA256,
                trustedDownloadSHA256: appModel.downloads.completedSourceIdentity(for: episode.episodeID)?.sha256,
                downloadFileURL: downloadRecord.flatMap(appModel.downloads.localFileURL(for:)),
                playerItemURL: appModel.playback.currentItemSourceIdentity?.assetURL
            )
            switch alignment {
            case .verified, .mismatched(canSwitchToTranscribedCopy: false):
                // No matched copy anywhere: seek best-effort, as a restart could not land closer.
                appModel.playback.seek(to: chapter.startTime, intent: .scrub)
                if appModel.playback.state != .playing {
                    appModel.playback.play()
                }
                return
            case .mismatched(canSwitchToTranscribedCopy: true):
                // Seeking the unproven item cannot honor the chapter time;
                // restarting from the matched download at that time can.
                break
            }
        }

        runPlaybackAction {
            try appModel.playEpisode(
                episode,
                at: chapter.startTime,
                matchingSourceSHA256: transcriptDocument.sourceFileSHA256,
                presentsNowPlaying: false,
                modelContext: modelContext
            )
        }
    }

    private func seekToTimestamp(_ seconds: TimeInterval, episode: EpisodeListItemSnapshot) {
        runPlaybackAction {
            try EpisodeTimestampPlayback.seek(to: seconds, episode: episode, appModel: appModel, modelContext: modelContext)
        }
    }

    private func completedTranscriptUpdatedAt(for episodeID: String?) -> Date? {
        guard let episodeID,
              let record = appModel.transcriptions.record(for: episodeID),
              record.state == .completed
        else {
            return nil
        }
        return record.updatedAt
    }

    private func snippet(from document: EpisodeTranscriptDocument?) -> String? {
        // 2 000 source chars amply cover a 220-char snippet after whitespace
        // collapsing; keeps the regex off 100-400 KB transcripts.
        guard let document else {
            return nil
        }
        let text = String(document.text.prefix(2_000))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return nil
        }

        return String(text.prefix(220))
    }
}

private struct TextContentTaskKey: Equatable {
    let identity: TextContentIdentity
    let isNowPlayingPresented: Bool
}

private struct TextContentIdentity: Equatable {
    let episodeID: String?
    let transcriptCompletedAt: Date?
}

/// Reads live byte progress in its own body, so download ticks re-evaluate this bar alone.
private struct EpisodeDetailActionBarSection: View {
    @Environment(OpenCastAppModel.self) private var appModel

    let episodeID: String
    let downloadRecord: EpisodeDownloadRecord?
    let detectAdsState: EpisodeDetectAdsMenuState
    let showsPauseButton: Bool
    let onTogglePlayback: () -> Void
    let onDownload: () -> Void
    let onResumeDownload: () -> Void
    let onCancelDownload: () -> Void
    let onDeleteDownload: () -> Void
    let onMakeAdFree: () -> Void

    var body: some View {
        EpisodeActionBar(
            downloadRecord: downloadRecord,
            downloadLiveProgress: appModel.downloads.byteProgress(for: episodeID),
            detectAdsState: detectAdsState,
            showsPauseButton: showsPauseButton,
            onTogglePlayback: onTogglePlayback,
            onDownload: onDownload,
            onResumeDownload: onResumeDownload,
            onCancelDownload: onCancelDownload,
            onDeleteDownload: onDeleteDownload,
            onMakeAdFree: onMakeAdFree
        )
    }
}

/// Reads live byte progress in its own body, so download ticks re-evaluate this card alone.
private struct EpisodeDetailPipelineSection: View {
    @Environment(OpenCastAppModel.self) private var appModel

    let episodeID: String
    let downloadRecord: EpisodeDownloadRecord?
    let transcription: EpisodeTranscriptionJobState
    let analysis: EpisodeAdAnalysisJobState?
    let onAction: (EpisodePipelineAction) -> Void

    var body: some View {
        if let state = EpisodePipelineState.make(
            episodeID: episodeID,
            queueStatus: appModel.adFreePass.queueStatus(for: episodeID),
            queueSnapshot: appModel.adFreePass.queueSnapshot,
            downloadRecord: downloadRecord,
            downloadLiveProgress: appModel.downloads.byteProgress(for: episodeID),
            transcription: transcription,
            unfinishedRegenerate: appModel.transcriptions.unfinishedRegenerate(for: episodeID),
            analysis: analysis,
            usesTrialForFreeTier: appModel.adAnalyses.analysisProgress(for: episodeID)?.isFreeTierTrial == true
        ) {
            EpisodePipelineCard(state: state, onAction: onAction)
        }
    }
}
