import Foundation
import OpenCastAnalysis

nonisolated struct PlaylistBuilderSectionOutcome: Equatable, Sendable {
    nonisolated enum Glyph: Equatable, Sendable {
        case fault
        case modelWords
    }

    private nonisolated enum Block: Equatable {
        case limit
        case duration(PlaylistBuilderDurationIssue)
        case failure(ConversationFailure)
        case freeTier
        case modelWords
    }

    let glyph: Glyph
    let title: String
    let cause: String
    let nextStep: String?

    init?(
        section: PlaylistBuilderSection,
        keyChange: AnalysisKeyRequiredReason?,
        provider: AnalysisProvider,
        modelLabel: String
    ) {
        guard let block = Self.block(for: section) else {
            return nil
        }
        let draftStood = section.draftStood
        let glyph: Glyph = block == .modelWords ? .modelWords : .fault
        self.glyph = glyph
        title = switch glyph {
        case .fault: draftStood ? PlaylistBuilderCopy.couldNotChangeTitle : PlaylistBuilderCopy.couldNotBuildTitle
        case .modelWords: draftStood ? PlaylistBuilderCopy.nothingChangedTitle : PlaylistBuilderCopy.nothingFoundTitle
        }
        switch block {
        case .duration(let issue):
            cause = PlaylistBuilderCopy.durationIssue(issue)
            nextStep = nil
        case .modelWords:
            cause = Self.modelText(section.closingText)
                ?? (draftStood ? PlaylistBuilderCopy.followUpWithoutWordsCause : PlaylistBuilderCopy.nothingFoundStandIn)
            nextStep = draftStood ? nil : PlaylistBuilderCopy.nothingFoundHint
        case .limit:
            cause = PlaylistBuilderCopy.limitWithoutDraftCause
            nextStep = PlaylistBuilderCopy.limitWithoutDraftNextStep
        case .freeTier:
            cause = PlaylistBuilderCopy.freeTierKeyCause
            nextStep = PlaylistBuilderCopy.freeTierKeyNextStep
        case .failure(let failure):
            let words = Self.words(
                for: failure,
                keyChange: keyChange,
                provider: provider,
                modelLabel: modelLabel,
                draftStood: draftStood
            )
            cause = words.cause
            nextStep = words.nextStep
        }
    }

    static func hasBlock(for section: PlaylistBuilderSection) -> Bool {
        block(for: section) != nil
    }

    private static func block(for section: PlaylistBuilderSection) -> Block? {
        guard let ending = section.ending else {
            return nil
        }
        if let issue = section.durationIssue {
            switch ending {
            case .proposed, .noProposal, .limitReached: return .duration(issue)
            default: break
            }
        }
        switch ending {
        case .proposed where section.madeDraft:
            return nil
        case .proposed:
            switch section.limit {
            case .turns, .toolCalls: return .limit
            case .tokens: return nil
            case nil: return .modelWords
            }
        case .noProposal:
            return .modelWords
        case .limitReached(.turns), .limitReached(.toolCalls):
            return .limit
        case .limitReached(.tokens), .failed(.missingSignature):
            return nil
        case .failed(let failure) where failure.allowsResume && section.madeDraft:
            return nil
        case .failed(let failure):
            return .failure(failure)
        case .freeTierKey:
            return .freeTier
        case .stopped, .consentRequired, .keyRequired, .keyCheckInconclusive, .providerChanged, .unavailable:
            return nil
        }
    }

    private static func modelText(_ closingText: String?) -> String? {
        guard let closingText, !closingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return closingText
    }

    private static func words(
        for failure: ConversationFailure,
        keyChange: AnalysisKeyRequiredReason?,
        provider: AnalysisProvider,
        modelLabel: String,
        draftStood: Bool
    ) -> (cause: String, nextStep: String) {
        switch failure {
        case .unreachable:
            return (PlaylistBuilderCopy.noConnectionCause(provider), PlaylistBuilderCopy.noConnectionNextStep)
        case .timeout:
            return (PlaylistBuilderCopy.timeoutCause(provider), PlaylistBuilderCopy.timeoutNextStep)
        case .rateLimited:
            return (PlaylistBuilderCopy.rateLimitCause(provider), PlaylistBuilderCopy.rateLimitNextStep)
        case .overloaded:
            return (PlaylistBuilderCopy.overloadedCause(provider), PlaylistBuilderCopy.overloadedNextStep)
        case .dailyLimit:
            return (PlaylistBuilderCopy.dailyLimitCause, PlaylistBuilderCopy.dailyLimitNextStep)
        case .billingOrQuota:
            return (PlaylistBuilderCopy.billingOrQuotaCause(provider), PlaylistBuilderCopy.billingOrQuotaNextStep(provider))
        case .invalidKey:
            return (PlaylistBuilderCopy.keyNotAcceptedCause(provider), PlaylistBuilderCopy.keyNotAcceptedNextStep)
        case .modelUnavailable:
            return (PlaylistBuilderCopy.modelUnavailableCause(modelLabel), PlaylistBuilderCopy.modelUnavailableNextStep)
        case .requestRejected:
            return (PlaylistBuilderCopy.requestNotAcceptedCause(provider), PlaylistBuilderCopy.requestNotAcceptedNextStep)
        case .malformedAnswer, .malformedToolCall:
            return (PlaylistBuilderCopy.unusableAnswerCause(modelLabel), PlaylistBuilderCopy.unusableAnswerNextStep)
        case .outputLimit:
            return (PlaylistBuilderCopy.answerCutOffCause(modelLabel), PlaylistBuilderCopy.answerCutOffNextStep)
        case .refused:
            return (PlaylistBuilderCopy.declinedCause(modelLabel), PlaylistBuilderCopy.declinedNextStep)
        case .keyRequired where keyChange == .keychainUnreadable:
            return (PlaylistBuilderCopy.keyUnreadableCause, PlaylistBuilderCopy.keyUnreadableNextStep)
        case .keyRequired:
            return (PlaylistBuilderCopy.keyChangedCause(provider), PlaylistBuilderCopy.keyChangedNextStep)
        case .missingSignature where draftStood:
            return (PlaylistBuilderCopy.cannotContinueWithDraftCause, PlaylistBuilderCopy.cannotContinueWithDraftNextStep)
        case .missingSignature:
            return (PlaylistBuilderCopy.cannotContinueWithoutDraftCause, PlaylistBuilderCopy.cannotContinueWithoutDraftNextStep)
        case .freeTier:
            return (PlaylistBuilderCopy.freeTierKeyCause, PlaylistBuilderCopy.freeTierKeyNextStep)
        }
    }
}
