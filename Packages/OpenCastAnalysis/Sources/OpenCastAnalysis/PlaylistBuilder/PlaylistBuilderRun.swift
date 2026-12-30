/// A playlist the model proposed. Nothing is saved until the listener says so.
public struct PlaylistBuilderDraft<ShowRef: Hashable & Sendable, EpisodeRef: Hashable & Sendable>: Sendable, Hashable {
    public enum Content: Sendable, Hashable {
        /// In playing order.
        case manual([EpisodeRef])
        case smart(PlaylistBuilderSmartRule<ShowRef>)
    }

    /// The id the model knows it by.
    public var handle: String
    public var name: String
    public var note: String
    public var content: Content
    var timeLimit: PlaylistBuilderTimeLimit?
}

public enum PlaylistBuilderOutcome: Sendable, Hashable {
    case proposed
    case noProposal
    case stopped
    case capReached
    case failed(ConversationFailure)

    public var name: String {
        switch self {
        case .proposed: "proposed"
        case .noProposal: "no_proposal"
        case .stopped: "stopped"
        case .capReached: "cap_reached"
        case .failed: "failed"
        }
    }
}

public struct PlaylistBuilderProgress: Sendable, Hashable {
    /// Sends for the current request, resends included.
    public var sends: Int
    /// Tool calls run for the current request.
    public var toolCalls: Int
    /// Summed over the session, so a caller that records usage can store the difference.
    public var usage: ConversationUsage
}

public enum PlaylistBuilderLimit: String, Sendable, Hashable, CaseIterable {
    case turns
    case toolCalls = "tool_calls"
    case tokens
}

public enum PlaylistBuilderDurationIssue: Sendable, Hashable {
    case unverified
    case tooLong
    case unknownLength
    case smartRule
}

public struct PlaylistBuilderResult<ShowRef: Hashable & Sendable, EpisodeRef: Hashable & Sendable>: Sendable, Hashable {
    public var outcome: PlaylistBuilderOutcome
    /// The drafts standing at the end, whatever the outcome.
    public var drafts: [PlaylistBuilderDraft<ShowRef, EpisodeRef>]
    /// The first limit that cut the run short or answered a call with the stop result.
    public var limit: PlaylistBuilderLimit?
    public var durationIssue: PlaylistBuilderDurationIssue?
    public var progress: PlaylistBuilderProgress
    /// Ids in proposals that no tool had returned, or that repeated.
    public var droppedIDs: Int
}

public enum PlaylistBuilderEvent<ShowRef: Hashable & Sendable, EpisodeRef: Hashable & Sendable>: Sendable {
    case modelText(String)
    case toolStarted(ConversationToolCall)
    /// `output` is what the model is sent: handles and scrubbed text only. `ran` is `nil` for a call
    /// answered with an error or the stop result.
    case toolFinished(ConversationToolCall, output: JSONValue, ran: PlaylistBuilderRanCall<ShowRef>?)
    case drafted(PlaylistBuilderDraft<ShowRef, EpisodeRef>, replacing: String?)
    case turnFinished(PlaylistBuilderProgress)
    /// Always last.
    case finished(PlaylistBuilderResult<ShowRef, EpisodeRef>)
}
