/// The engine never looks inside a `ShowRef` or an `EpisodeRef`: the model gets a short handle
/// and a draft gets the reference back, so whatever identifies a show or an episode stays with
/// the adapter. Text arrives plain, not HTML; the engine removes links and email addresses.
public protocol PlaylistBuilderLibrary: Sendable {
    associatedtype ShowRef: Hashable & Sendable
    associatedtype EpisodeRef: Hashable & Sendable

    /// Every show the listener follows, in one stable order.
    func shows() async -> [PlaylistBuilderShow<ShowRef>]
    func episodes(_ query: PlaylistBuilderEpisodeQuery<ShowRef>) async -> PlaylistBuilderEpisodePage<ShowRef, EpisodeRef>
    /// Best match first, each row's `about` the matching text. `nil` while the index is not ready.
    func search(_ text: String, _ query: PlaylistBuilderEpisodeQuery<ShowRef>) async -> PlaylistBuilderEpisodePage<ShowRef, EpisodeRef>?
    /// In the order asked, each with its longer description; an episode no longer there is left out.
    func details(_ episodes: [EpisodeRef]) async -> [PlaylistBuilderEpisode<ShowRef, EpisodeRef>]
    func playlists() async -> [PlaylistBuilderExistingPlaylist<ShowRef>]
    /// What the rule selects today: the count, and its first `limit` rows in the rule's order.
    /// As in a smart playlist, unplayed means not finished: it selects episodes in progress too.
    func preview(_ rule: PlaylistBuilderSmartRule<ShowRef>, limit: Int) async -> PlaylistBuilderEpisodePage<ShowRef, EpisodeRef>
}

public enum PlaylistBuilderListeningState: String, Sendable, Hashable, CaseIterable {
    case unplayed
    case inProgress = "in_progress"
    case played
}

public enum PlaylistBuilderSort: String, Sendable, Hashable, CaseIterable {
    case newest
    case oldest
    case longest
    case shortest
}

public struct PlaylistBuilderShow<ShowRef: Hashable & Sendable>: Sendable, Hashable {
    public var ref: ShowRef
    public var title: String
    public var author: String?
    public var categories: [String]
    public var language: String?
    public var episodeCount: Int
    public var unplayedCount: Int
    public var newest: PlaylistBuilderDay?
    public var about: String

    public init(
        ref: ShowRef,
        title: String,
        author: String?,
        categories: [String],
        language: String?,
        episodeCount: Int,
        unplayedCount: Int,
        newest: PlaylistBuilderDay?,
        about: String
    ) {
        self.ref = ref
        self.title = title
        self.author = author
        self.categories = categories
        self.language = language
        self.episodeCount = episodeCount
        self.unplayedCount = unplayedCount
        self.newest = newest
        self.about = about
    }
}

public struct PlaylistBuilderEpisode<ShowRef: Hashable & Sendable, EpisodeRef: Hashable & Sendable>: Sendable, Hashable {
    public var ref: EpisodeRef
    public var show: ShowRef
    public var title: String
    public var day: PlaylistBuilderDay?
    public let durationSeconds: Double?
    public var state: PlaylistBuilderListeningState
    public var about: String?

    public init(
        ref: EpisodeRef,
        show: ShowRef,
        title: String,
        day: PlaylistBuilderDay?,
        durationSeconds: Double?,
        state: PlaylistBuilderListeningState,
        about: String?
    ) {
        self.ref = ref
        self.show = show
        self.title = title
        self.day = day
        self.durationSeconds = durationSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.state = state
        self.about = about
    }
}

public struct PlaylistBuilderEpisodePage<ShowRef: Hashable & Sendable, EpisodeRef: Hashable & Sendable>: Sendable, Hashable {
    public var rows: [PlaylistBuilderEpisode<ShowRef, EpisodeRef>]
    /// How many episodes match in all, before `offset` and `limit`.
    public var total: Int

    public init(rows: [PlaylistBuilderEpisode<ShowRef, EpisodeRef>], total: Int) {
        self.rows = rows
        self.total = total
    }
}

public struct PlaylistBuilderEpisodeQuery<ShowRef: Hashable & Sendable>: Sendable, Hashable {
    /// `nil` for every show.
    public var shows: [ShowRef]?
    /// `nil` for any.
    public var state: PlaylistBuilderListeningState?
    /// Inclusive.
    public var publishedAfter: PlaylistBuilderDay?
    /// Exclusive.
    public var publishedBefore: PlaylistBuilderDay?
    /// Inclusive. An episode of unknown length matches no minutes bound.
    public var minimumMinutes: Int?
    /// Exclusive.
    public var maximumMinutes: Int?
    public var sort: PlaylistBuilderSort
    public var offset: Int
    public var limit: Int
    /// Whether each row should carry its short description.
    public var includesAbout: Bool

    public init(
        shows: [ShowRef]? = nil,
        state: PlaylistBuilderListeningState? = nil,
        publishedAfter: PlaylistBuilderDay? = nil,
        publishedBefore: PlaylistBuilderDay? = nil,
        minimumMinutes: Int? = nil,
        maximumMinutes: Int? = nil,
        sort: PlaylistBuilderSort = .newest,
        offset: Int = 0,
        limit: Int,
        includesAbout: Bool = false
    ) {
        self.shows = shows
        self.state = state
        self.publishedAfter = publishedAfter
        self.publishedBefore = publishedBefore
        self.minimumMinutes = minimumMinutes
        self.maximumMinutes = maximumMinutes
        self.sort = sort
        self.offset = offset
        self.limit = limit
        self.includesAbout = includesAbout
    }
}

/// The clauses a smart playlist's rule has today, and no others.
public struct PlaylistBuilderSmartRule<ShowRef: Hashable & Sendable>: Sendable, Hashable {
    /// `nil` for every show, shows followed later included. Never empty.
    public var shows: [ShowRef]?
    public var priorityShows: [ShowRef]
    /// `nil` for any.
    public var state: PlaylistBuilderListeningState?
    /// Inclusive.
    public var minimumMinutes: Int?
    /// Exclusive.
    public var maximumMinutes: Int?
    public var maximumAgeDays: Int?
    public var sort: PlaylistBuilderSort
    /// `nil` for no limit.
    public var limit: Int?

    public init(
        shows: [ShowRef]?,
        priorityShows: [ShowRef] = [],
        state: PlaylistBuilderListeningState?,
        minimumMinutes: Int? = nil,
        maximumMinutes: Int? = nil,
        maximumAgeDays: Int? = nil,
        sort: PlaylistBuilderSort,
        limit: Int? = nil
    ) {
        self.shows = shows
        self.priorityShows = priorityShows
        self.state = state
        self.minimumMinutes = minimumMinutes
        self.maximumMinutes = maximumMinutes
        self.maximumAgeDays = maximumAgeDays
        self.sort = sort
        self.limit = limit
    }
}

public struct PlaylistBuilderExistingPlaylist<ShowRef: Hashable & Sendable>: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case manual(episodeCount: Int)
        case smart(PlaylistBuilderSmartRule<ShowRef>)
    }

    public var name: String
    public var kind: Kind

    public init(name: String, kind: Kind) {
        self.name = name
        self.kind = kind
    }
}
