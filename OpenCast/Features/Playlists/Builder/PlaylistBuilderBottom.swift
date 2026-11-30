import OpenCastAnalysis

nonisolated enum PlaylistBuilderBottom: Equatable, Sendable {
    case consent
    case stop(isStopping: Bool)
    case openSettings
    case tryAgainOnNewSession(prominent: Bool)
    case newRequest(line: String?)
    case nothing
    case tryAgain
    case build(PlaylistBuilderKeyState?)
    case followUp
    case request

    init(
        surface: PlaylistBuilderSurface,
        activity: PlaylistBuilderSession.Activity,
        ending: PlaylistBuilderSession.Ending?,
        endOfConversation: PlaylistBuilderSession.EndOfConversation?,
        keyChange: AnalysisKeyRequiredReason?,
        canContinue: Bool,
        lastSectionMadeDraft: Bool,
        hasDrafts: Bool
    ) {
        if surface == .gone {
            self = .nothing
        } else if surface == .consent {
            self = .consent
        } else if activity != .idle {
            self = .stop(isStopping: activity == .stopping)
        } else if let endOfConversation {
            self = Self.ended(endOfConversation, ending: ending, keyChange: keyChange, hasDrafts: hasDrafts)
        } else if canContinue, !lastSectionMadeDraft {
            self = .tryAgain
        } else if case .form(let keyState) = surface {
            self = .build(keyState)
        } else {
            self = hasDrafts ? .followUp : .request
        }
    }

    private static func ended(
        _ end: PlaylistBuilderSession.EndOfConversation,
        ending: PlaylistBuilderSession.Ending?,
        keyChange: AnalysisKeyRequiredReason?,
        hasDrafts: Bool
    ) -> Self {
        switch end {
        case .keyRejected:
            .openSettings
        case .unsendable where ending == .failed(.modelUnavailable):
            .openSettings
        case .freeTierKey:
            .tryAgainOnNewSession(prominent: false)
        case .keyChanged where keyChange == .keychainUnreadable:
            .tryAgainOnNewSession(prominent: true)
        case .keyChanged:
            .newRequest(line: nil)
        case .budgetSpent:
            .newRequest(line: hasDrafts
                ? PlaylistBuilderCopy.sessionFullWithDraftLine
                : PlaylistBuilderCopy.sessionFullWithoutDraftLine)
        case .unsendable:
            .newRequest(line: hasDrafts
                ? PlaylistBuilderCopy.cannotContinueWithDraftLine
                : PlaylistBuilderCopy.cannotContinueWithoutDraftLine)
        case .saved, .dataDeleted:
            .nothing
        }
    }
}
