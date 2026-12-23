import Foundation
import SwiftData

extension OpenCastAppModel {
    func evaluateNotices() async {
        await notices.evaluate(
            onboardingCompletedAt: { onboardingState.completedAt },
            isQuiet: {
                !isNowPlayingPresented
                    && !parakeetPreparer.isToastPresented
                    && analysisKeyRequired.request == nil
                    && library.state == .idle
            },
            signals: { noticeSignals }
        )
    }

    func actOnNotice(_ notice: Notice, modelContext: ModelContext) {
        notices.retire(ruleID: notice.id, modelContext: modelContext)
        requestSettingsPresentation(notice.route)
    }

    private var noticeSignals: NoticeSignals {
        NoticeSignals(
            now: .now,
            transcriptionChoice: transcriptionModels.selectedChoice,
            prefersAppleSpeech: transcriptionEngineSettings.prefersAppleSpeech,
            isAccurateInstalled: transcriptionModels.isKnownInstalled(.parakeet),
            isAccurateOperationRunning: transcriptionModels.isOperationRunning(for: .parakeet),
            transcripts: transcriptions.records,
            freeSpace: { await DownloadsDeviceCapacity.availableForImportantUsage() }
        )
    }
}
