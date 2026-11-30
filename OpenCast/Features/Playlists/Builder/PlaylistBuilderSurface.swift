nonisolated enum PlaylistBuilderSurface: Equatable, Sendable {
    case gone
    case consent
    case column
    case form(PlaylistBuilderKeyState?)

    init(
        holdsSession: Bool,
        isKeyRemoved: Bool,
        ending: PlaylistBuilderSession.Ending?,
        endOfConversation: PlaylistBuilderSession.EndOfConversation?,
        isConsentGranted: Bool,
        answeredNotNow: Bool,
        drawsSection: Bool
    ) {
        if ending == .unavailable || endOfConversation == .dataDeleted || (!holdsSession && !isKeyRemoved) {
            self = .gone
        } else if !holdsSession {
            self = .form(.removed)
        } else if endOfConversation == nil,
                  (ending == .consentRequired && !answeredNotNow) || (ending == .providerChanged && !isConsentGranted) {
            self = .consent
        } else if drawsSection {
            self = .column
        } else {
            self = .form(PlaylistBuilderKeyState(ending: ending))
        }
    }
}
