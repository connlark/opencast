import Foundation
import SwiftData

extension OpenCastAppModel {
    func evaluateNotices(modelContext: ModelContext) async {
        await notices.evaluate(
            quiet: { noticeQuietFacts },
            signals: { noticeSignals },
            modelContext: modelContext
        )
    }

    func actOnNotice(ruleID: String, modelContext: ModelContext) {
        switch notices.act(ruleID: ruleID, modelContext: modelContext) {
        case .openSettings(let route, let highlight)?:
            requestSettingsPresentation(route, highlight: highlight)
        case nil:
            break
        }
    }

    private var noticeQuietFacts: NoticeQuietFacts {
        NoticeQuietFacts(
            onboardingCompletedAt: onboardingState.completedAt,
            isNowPlayingPresented: isNowPlayingPresented,
            isParakeetToastPresented: parakeetPreparer.isToastPresented,
            hasKeyRequiredRequest: analysisKeyRequired.request != nil,
            isLibraryIdle: library.state == .idle
        )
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
