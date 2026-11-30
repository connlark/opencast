nonisolated enum PlaylistBuilderKeyState: Equatable, Sendable {
    case freeTier, unconfirmed, unreadable, removed

    init?(ending: PlaylistBuilderSession.Ending?) {
        guard let ending else {
            return nil
        }
        switch ending {
        case .freeTierKey:
            self = .freeTier
        case .keyCheckInconclusive:
            self = .unconfirmed
        case .keyRequired(.keychainUnreadable):
            self = .unreadable
        case .keyRequired(.noKey):
            self = .removed
        default:
            return nil
        }
    }
}
