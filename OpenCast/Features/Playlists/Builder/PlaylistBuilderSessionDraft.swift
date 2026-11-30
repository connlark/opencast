import Foundation

nonisolated struct PlaylistBuilderSessionDraft: Identifiable, Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case manual([EpisodeListItemSnapshot])
        /// The rule's shows may be empty when `namedShows` is set; never save it so, because
        /// `normalized()` reads an empty list as every show.
        case smart(rule: PlaylistRule, namedShows: Bool, matchesNow: Int)
    }

    let id: String
    let requestID: Int
    var name: String
    let note: String
    var content: Content
    var lostListenerEdits: Bool
    /// Save took shows no longer followed out of the rule, and left the draft to be shown again.
    var lostUnfollowedShows = false
}
