import Foundation

/// `nil` hides the card. The first matching rule wins, so rule order matters.
struct EpisodePipelineState: Equatable {
    let title: String
    let steps: [EpisodePipelineStep]
    let footnote: String?
    let action: EpisodePipelineAction?
    var footerAction: EpisodePipelineAction? = nil

    static let passTitle = "Making this episode ad-free"
    static let passFailedTitle = "Couldn't make this episode ad-free"
    static let downloadingTitle = "Downloading…"
    static let downloadFailedTitle = "Download didn't finish"
    static let downloadPausedTitle = "Download paused"
    static let transcribingTitle = "Generating transcript…"
    static let transcriptFailedTitle = "Transcript didn't finish"
    static let transcriptPausedTitle = "Transcript paused"
    static let analyzingTitle = "Detecting ads…"
    static let analysisFailedTitle = "Ad detection didn't finish"
    static let cloudUnavailableTitle = "Cloud detection unavailable"
    static let preparingModelDetail = "Preparing speech model…"

    static let downloadFailedMessage = "The download couldn't finish."
    static let downloadMissingMessage = "The downloaded file is missing."
    static let transcriptFailedMessage = "The transcript couldn't be completed."
    static let transcriptCancelledMessage = "The transcript was cancelled."
    static let analysisFailedMessage = "Ad detection couldn't finish."
    static let pausedFootnote = "Paused — resume anytime."
    static let appleSpeechRestartFootnote = "Paused — Apple transcription starts over from the beginning."
    static let modelConsentFootnote = "A speech model download is needed to continue."
    /// Says why the phone's audio is uploading without claiming why the
    /// server needed it: a source mismatch or a failed origin fetch.
    static let cloudUploadFootnote = "Uploading your downloaded audio so ad skips match what you hear."

    /// Raw server strings never render on the card; fixed copy per persisted failure kind
    /// survives a relaunch.
    static func analysisFailedMessage(for kind: EpisodeAnalysisFailureKind?) -> String {
        switch kind {
        case .serviceUnavailable:
            "Couldn't reach the ad detection service. Try again."
        case .timedOut:
            "Ad detection took too long. Try again."
        case .interrupted:
            "Ad detection was interrupted. Try again."
        case .validationExhausted:
            "Ad boundaries couldn't be verified for this transcript. You can still retry."
        case .capExceeded:
            "Ad detection has reached today's limit."
        case .providerRejectedKey:
            "Your provider didn't accept the key. Check it in Settings › AI Services."
        case .providerLimited:
            "Your provider is busy or at its limit. Try again later."
        case .providerDailyLimit:
            "Your Google key has used its daily limit, which resets at midnight Pacific time."
        case .providerFreeTier:
            "Your Google key is on Google's free tier, which is too limited for ad detection. Set up billing for its project in Google AI Studio."
        case .providerFreeTierRetry:
            "Your Google key is on Google's free tier, and opencast's trial service couldn't finish this episode right now. Try again later."
        case .providerFreeTierRunBound:
            "Your Google key is on Google's free tier, and this run needs more than opencast's trial service allows. Set up billing for the key's project in Google AI Studio."
        case .localNetworkDenied:
            AIServicesCopy.localNetworkDenied
        case .noMatchingProvider:
            AIServicesCopy.noMatchingProvider
        case .customEndpointNeedsTest:
            AIServicesCopy.customEndpointNeedsTest
        case .providerUnavailable:
            "Couldn't reach your provider. Try again."
        case .keyRequiredNoKey:
            "Add a key in Settings › AI Services to detect ads."
        case .keyRequiredTrialExhausted:
            "Your free analyses are used. Add a key in Settings › AI Services."
        case .keyRequiredTrialPaused:
            "Free analyses are paused for now. Add a key in Settings › AI Services."
        case .keyRequiredTrialRunBound:
            "This episode is too long for a free analysis. Add a key in Settings › AI Services."
        case .keyRequiredProxyUnavailable:
            "Couldn't reach the free analysis service. Add a key in Settings › AI Services, or try again later."
        case .keyRequiredKeychainUnreadable:
            "Your saved key couldn't be read. Unlock your device and try again."
        case .generic, .insufficientSeconds, nil:
            analysisFailedMessage
        }
    }

    static func make(
        episodeID: String,
        queueStatus: AdFreePassQueueEpisodeStatus,
        queueSnapshot: AdFreePassQueueSnapshot,
        downloadRecord: EpisodeDownloadRecord?,
        downloadLiveProgress: DownloadByteProgress? = nil,
        transcription: EpisodeTranscriptionJobState,
        unfinishedRegenerate: EpisodeUnfinishedRegenerate? = nil,
        analysis: EpisodeAdAnalysisJobState?,
        usesTrialForFreeTier: Bool = false
    ) -> EpisodePipelineState? {
        if queueStatus == .running {
            return activePassState(
                stage: queueSnapshot.currentStage,
                downloadRecord: downloadRecord,
                downloadLiveProgress: downloadLiveProgress
            )
        }

        let stoppedRegenerate = transcriptDone(transcription) && downloadRecord?.state == .completed
            ? stoppedRegenerateState(unfinishedRegenerate)
            : nil
        // A stopped Regenerate put back the transcript that keeps this analysis current. Nothing
        // else below outranks it.
        if case .completed(_, isStale: false) = analysis {
            return stoppedRegenerate
        }

        if case .remoteParked(let reason) = queueStatus {
            return remoteParkedState(reason: reason, downloadRecord: downloadRecord)
        }

        let isPendingHead = queueSnapshot.pendingItems.first?.episodeID == episodeID

        if queueSnapshot.state == .awaitingModelConsent, isPendingHead {
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(download: completedOrWaiting(downloadRecord), transcribe: .waiting, detect: .waiting),
                footnote: modelConsentFootnote,
                action: .downloadModel(byteCount: queueSnapshot.pendingModelConsentByteCount)
            )
        }

        if queueSnapshot.state == .pausedInterrupted, isPendingHead {
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(download: completedOrWaiting(downloadRecord), transcribe: .waiting, detect: .waiting),
                footnote: pausedFootnote,
                action: .resumeQueue
            )
        }

        if case .queued(let ahead) = queueStatus {
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(
                    download: completedOrWaiting(downloadRecord),
                    transcribe: transcriptDone(transcription) ? .done : .waiting,
                    detect: .waiting
                ),
                footnote: ahead > 0 ? "Queued — \(ahead) ahead" : "Queued",
                action: .removeFromQueue
            )
        }

        if case .failed(let message) = queueStatus {
            return failedPassState(
                message: message,
                downloadRecord: downloadRecord,
                transcription: transcription,
                analysis: analysis
            )
        }

        if case .keyRequired(let reason) = queueStatus {
            return failedPassState(
                message: analysisFailedMessage(for: EpisodeAnalysisFailureKind(keyRequired: reason)),
                downloadRecord: downloadRecord,
                transcription: transcription,
                analysis: analysis
            )
        }

        if case .cloudUnavailable(let message) = queueStatus {
            return cloudUnavailableState(
                message: message,
                downloadRecord: downloadRecord,
                transcription: transcription
            )
        }

        switch downloadRecord?.state {
        case .downloading:
            return EpisodePipelineState(
                title: downloadingTitle,
                steps: [EpisodePipelineStep(
                    kind: .download,
                    status: .running(
                        fraction: downloadFraction(downloadRecord, live: downloadLiveProgress),
                        detail: nil
                    )
                )],
                footnote: nil,
                action: .cancelDownload
            )
        case .failed:
            return soloFailure(kind: .download, title: downloadFailedTitle, message: downloadFailedMessage, action: .retryDownload)
        case .missing:
            return soloFailure(kind: .download, title: downloadFailedTitle, message: downloadMissingMessage, action: .retryDownload)
        case .paused:
            return EpisodePipelineState(
                title: downloadPausedTitle,
                steps: [EpisodePipelineStep(kind: .download, status: .waiting)],
                footnote: pausedFootnote,
                action: .resumeDownload
            )
        case .completed, nil:
            break
        }

        switch transcription {
        case .running(let progress):
            return EpisodePipelineState(
                title: transcribingTitle,
                steps: [EpisodePipelineStep(kind: .transcribe, status: transcribingStatus(progress))],
                footnote: nil,
                action: .cancelTranscription
            )
        case .failed:
            return failedTranscriptState
        case .cancelled:
            return soloFailure(kind: .transcribe, title: transcriptFailedTitle, message: transcriptCancelledMessage, action: .retryTranscription)
        case .interrupted(let record):
            return pausedTranscriptState(startsOver: record.isAppleSpeechTranscript)
        case .unavailable, .downloadRequired, .modelRequired, .modelBusy, .ready, .completed:
            break
        }

        switch analysis {
        case .running:
            // The analysis stage has no cancel API, so the card offers none.
            return EpisodePipelineState(
                title: analyzingTitle,
                steps: [EpisodePipelineStep(kind: .detectAds, status: .running(fraction: nil, detail: nil))],
                footnote: usesTrialForFreeTier ? AIServicesCopy.freeTierCardFootnote : nil,
                action: nil
            )
        case .failed(let record, isStale: false):
            return soloFailure(kind: .detectAds, title: analysisFailedTitle, message: analysisFailedMessage(for: record.failureKind), action: .retryAnalysis)
        case .failed, .completed, .unavailable, .ready, nil:
            return stoppedRegenerate
        }
    }

    private static func stoppedRegenerateState(
        _ unfinishedRegenerate: EpisodeUnfinishedRegenerate?
    ) -> EpisodePipelineState? {
        switch unfinishedRegenerate {
        case .paused(let engine, _):
            pausedTranscriptState(startsOver: !engine.resumesAtCheckpoint)
        case .failed:
            failedTranscriptState
        case nil:
            nil
        }
    }

    private static var failedTranscriptState: EpisodePipelineState {
        soloFailure(kind: .transcribe, title: transcriptFailedTitle, message: transcriptFailedMessage, action: .retryTranscription)
    }

    private static func pausedTranscriptState(startsOver: Bool) -> EpisodePipelineState {
        EpisodePipelineState(
            title: transcriptPausedTitle,
            steps: [EpisodePipelineStep(kind: .transcribe, status: .waiting)],
            footnote: startsOver ? appleSpeechRestartFootnote : pausedFootnote,
            action: startsOver ? .retryTranscription : .resumeTranscription
        )
    }

    private static func activePassState(
        stage: EpisodeAdFreePassStage?,
        downloadRecord: EpisodeDownloadRecord?,
        downloadLiveProgress: DownloadByteProgress? = nil
    ) -> EpisodePipelineState? {
        switch stage {
        case .downloadingEpisode, .idle, .unavailable, nil:
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(
                    download: .running(
                        fraction: downloadFraction(downloadRecord, live: downloadLiveProgress),
                        detail: nil
                    ),
                    transcribe: .waiting,
                    detect: .waiting
                ),
                footnote: nil,
                action: .cancelPass
            )
        case .awaitingModelDownloadConsent(let byteCount):
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(download: .done, transcribe: .waiting, detect: .waiting),
                footnote: modelConsentFootnote,
                action: .downloadModel(byteCount: byteCount)
            )
        case .installingModel(let progress):
            let fraction = progress.totalByteCount > 0
                ? Double(progress.completedByteCount) / Double(progress.totalByteCount)
                : nil
            return preparingModelState(fraction: fraction)
        case .installingSpeechAssets(let fraction):
            return preparingModelState(fraction: fraction)
        case .transcribing(let progress):
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(download: .done, transcribe: transcribingStatus(progress), detect: .waiting),
                footnote: nil,
                action: .cancelPass
            )
        case .analyzing(let steps):
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(download: .done, transcribe: .done, detect: .running(fraction: nil, detail: nil)),
                footnote: steps?.isFreeTierTrial == true ? AIServicesCopy.freeTierCardFootnote : nil,
                action: .cancelPass
            )
        case .cloudQueued:
            return cloudPreparingState(.cloudQueued, downloadRecord: downloadRecord)
        case .cloudVerifying:
            return cloudPreparingState(.cloudVerifying, downloadRecord: downloadRecord)
        case .cloudUploadingExactCopy(let completedParts, let totalParts):
            return cloudPreparingState(
                .cloudUploadingExactCopy(completedParts: completedParts, totalParts: totalParts),
                footnote: cloudUploadFootnote,
                downloadRecord: downloadRecord
            )
        case .cloudWaitingForCredits:
            return cloudPreparingState(.cloudWaitingForCredits, downloadRecord: downloadRecord)
        case .cloudTranscribing(let progress):
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(
                    download: .done,
                    transcribe: .running(
                        fraction: progress?.fractionCompleted,
                        detail: progress?.estimate?.displayText ?? "Transcribing in the cloud…"
                    ),
                    detect: .waiting
                ),
                footnote: nil,
                action: .cancelPass
            )
        case .cloudFinishing:
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(
                    download: .done,
                    transcribe: .running(fraction: nil, detail: EpisodeAdFreePassPresentation.cloudFinishing.statusText),
                    detect: .waiting
                ),
                footnote: nil,
                action: .cancelPass
            )
        case .cloudUnavailable(let message):
            return cloudUnavailableState(
                message: message,
                downloadRecord: downloadRecord,
                transcription: .unavailable
            )
        case .cloudParked(let reason):
            return remoteParkedState(reason: reason, downloadRecord: downloadRecord)
        case .interrupted:
            return EpisodePipelineState(
                title: passTitle,
                steps: passSteps(download: completedOrWaiting(downloadRecord), transcribe: .waiting, detect: .waiting),
                footnote: pausedFootnote,
                action: .resumeQueue
            )
        case .failed(let message):
            return failedPassState(message: message, downloadRecord: downloadRecord, transcription: .unavailable, analysis: nil)
        case .completed:
            return nil
        }
    }

    private static func failedPassState(
        message: String,
        downloadRecord: EpisodeDownloadRecord?,
        transcription: EpisodeTranscriptionJobState,
        analysis: EpisodeAdAnalysisJobState?
    ) -> EpisodePipelineState {
        var download: EpisodePipelineStepStatus = switch downloadRecord?.state {
        case .completed: .done
        case .failed: .failed(message: downloadFailedMessage)
        case .missing: .failed(message: downloadMissingMessage)
        case .downloading, .paused, nil: .waiting
        }
        var transcribe: EpisodePipelineStepStatus = switch transcription {
        case .completed: .done
        case .failed: .failed(message: transcriptFailedMessage)
        case .cancelled: .failed(message: transcriptCancelledMessage)
        default: .waiting
        }
        var detect: EpisodePipelineStepStatus = .waiting
        if case .failed(let record, isStale: false) = analysis {
            detect = .failed(message: analysisFailedMessage(for: record.failureKind))
        }

        // The queue outcome message names the failure when no persisted store
        // state does; pin it on the first step that never completed.
        if !download.isFailed, !transcribe.isFailed, !detect.isFailed {
            if download != .done {
                download = .failed(message: message)
            } else if transcribe != .done {
                transcribe = .failed(message: message)
            } else {
                detect = .failed(message: message)
            }
        }

        return EpisodePipelineState(
            title: passFailedTitle,
            steps: passSteps(download: download, transcribe: transcribe, detect: detect),
            footnote: nil,
            action: .retryPass
        )
    }

    private static func cloudPreparingState(
        _ presentation: EpisodeAdFreePassPresentation,
        footnote: String? = nil,
        downloadRecord: EpisodeDownloadRecord?
    ) -> EpisodePipelineState {
        EpisodePipelineState(
            title: passTitle,
            steps: passSteps(
                download: completedOrWaiting(downloadRecord),
                transcribe: .running(fraction: nil, detail: presentation.statusText),
                detect: .waiting
            ),
            footnote: footnote,
            action: .cancelPass
        )
    }

    private static func cloudUnavailableState(
        message: String,
        downloadRecord: EpisodeDownloadRecord?,
        transcription: EpisodeTranscriptionJobState
    ) -> EpisodePipelineState {
        EpisodePipelineState(
            title: cloudUnavailableTitle,
            steps: passSteps(
                download: completedOrWaiting(downloadRecord),
                transcribe: transcriptDone(transcription) ? .done : .waiting,
                detect: .failed(message: message)
            ),
            footnote: nil,
            action: .detectOnDevice
        )
    }

    private static func remoteParkedState(
        reason: RemoteTranscriptionJobExit,
        downloadRecord: EpisodeDownloadRecord?
    ) -> EpisodePipelineState {
        EpisodePipelineState(
            title: RemoteTranscriptionStatusPresentation.parkedTitle,
            steps: passSteps(download: completedOrWaiting(downloadRecord), transcribe: .waiting, detect: .waiting),
            footnote: RemoteTranscriptionStatusPresentation.parkedDetail(for: reason),
            action: .cancelPass,
            footerAction: .resumeQueue
        )
    }

    private static func preparingModelState(fraction: Double?) -> EpisodePipelineState {
        let detail = if let fraction {
            "\(preparingModelDetail) \(Int((fraction * 100).rounded()))%"
        } else {
            preparingModelDetail
        }
        return EpisodePipelineState(
            title: passTitle,
            steps: passSteps(
                download: .done,
                transcribe: .running(fraction: fraction, detail: detail),
                detect: .waiting
            ),
            footnote: nil,
            action: .cancelPass
        )
    }

    private static func soloFailure(
        kind: EpisodePipelineStepKind,
        title: String,
        message: String,
        action: EpisodePipelineAction
    ) -> EpisodePipelineState {
        EpisodePipelineState(
            title: title,
            steps: [EpisodePipelineStep(kind: kind, status: .failed(message: message))],
            footnote: nil,
            action: action
        )
    }

    private static func passSteps(
        download: EpisodePipelineStepStatus,
        transcribe: EpisodePipelineStepStatus,
        detect: EpisodePipelineStepStatus
    ) -> [EpisodePipelineStep] {
        [
            EpisodePipelineStep(kind: .download, status: download),
            EpisodePipelineStep(kind: .transcribe, status: transcribe),
            EpisodePipelineStep(kind: .detectAds, status: detect)
        ]
    }

    private static func completedOrWaiting(_ record: EpisodeDownloadRecord?) -> EpisodePipelineStepStatus {
        record?.state == .completed ? .done : .waiting
    }

    private static func transcriptDone(_ transcription: EpisodeTranscriptionJobState) -> Bool {
        if case .completed = transcription {
            return true
        }
        return false
    }

    private static func downloadFraction(
        _ record: EpisodeDownloadRecord?,
        live: DownloadByteProgress?
    ) -> Double? {
        if let fraction = live?.fractionCompleted {
            return fraction
        }
        guard let record, let expected = record.bytesExpected, expected > 0 else {
            return nil
        }
        return min(max(Double(record.bytesReceived) / Double(expected), 0), 1)
    }

    private static func transcribingStatus(_ progress: EpisodeTranscriptionProgress) -> EpisodePipelineStepStatus {
        progress.isPreparingModel
            ? .running(fraction: nil, detail: preparingModelDetail)
            : .running(fraction: progress.fractionCompleted, detail: transcribingDetail(progress))
    }

    private static func transcribingDetail(_ progress: EpisodeTranscriptionProgress) -> String? {
        guard progress.audioDuration > 0 else {
            return nil
        }
        return "\(progress.completedDuration.formattedPlaybackDuration) of \(progress.audioDuration.formattedPlaybackDuration)"
    }
}
