/// Handles are minted in the order rows are first returned and kept for the session, so a
/// follow-up can refer back and a reloaded library cannot shift them.
struct PlaylistBuilderHandles<ShowRef: Hashable & Sendable, EpisodeRef: Hashable & Sendable>: Sendable {
    struct Episode: Sendable {
        var ref: EpisodeRef
        var durationSeconds: Double?
    }

    private(set) var shows: [String: ShowRef] = [:]
    private(set) var episodes: [String: Episode] = [:]
    private var showHandles: [ShowRef: String] = [:]
    private var episodeHandles: [EpisodeRef: String] = [:]

    mutating func handle(forShow ref: ShowRef) -> String {
        if let handle = showHandles[ref] { return handle }
        let handle = "s\(showHandles.count + 1)"
        showHandles[ref] = handle
        shows[handle] = ref
        return handle
    }

    mutating func handle(forEpisode ref: EpisodeRef, durationSeconds: Double?) -> String {
        if let handle = episodeHandles[ref] {
            episodes[handle]?.durationSeconds = durationSeconds
            return handle
        }
        let handle = "e\(episodeHandles.count + 1)"
        episodeHandles[ref] = handle
        episodes[handle] = Episode(ref: ref, durationSeconds: durationSeconds)
        return handle
    }
}

struct PlaylistBuilderArgumentError: Error, Sendable {
    var message: String
}

/// A null argument reads as an absent one: a strict OpenAI schema sends null for every optional
/// argument the model leaves out.
struct PlaylistBuilderArguments: Sendable {
    typealias Failure = PlaylistBuilderArgumentError

    let members: [JSONMember]

    func value(_ name: String) -> JSONValue? {
        guard let value = members.first(where: { $0.key == name })?.value, value != .null else { return nil }
        return value
    }

    func string(_ name: String) throws(Failure) -> String? {
        guard let value = value(name) else { return nil }
        guard case .string(let text) = value else { throw Failure(message: "`\(name)` must be a string.") }
        return text
    }

    func requiredString(_ name: String) throws(Failure) -> String {
        guard let text = try string(name) else { throw Failure(message: "`\(name)` is required.") }
        return text
    }

    func integer(_ name: String) throws(Failure) -> Int? {
        guard let value = value(name) else { return nil }
        if case .number(let number) = value {
            switch number {
            case .unsigned(let unsigned):
                if let exact = Int(exactly: unsigned) { return exact }
            case .negative(let negative):
                return Int(negative)
            case .double(let double):
                if let exact = Int(exactly: double) { return exact }
            }
        }
        throw Failure(message: "`\(name)` must be an integer.")
    }

    func strings(_ name: String) throws(Failure) -> [String]? {
        guard let value = value(name) else { return nil }
        guard case .array(let values) = value else { throw Failure(message: "`\(name)` must be a list of ids.") }
        var texts: [String] = []
        for element in values {
            guard case .string(let text) = element else { throw Failure(message: "`\(name)` must be a list of ids.") }
            texts.append(text)
        }
        return texts
    }

    func choice<Value: RawRepresentable & CaseIterable>(_ name: String, _ type: Value.Type) throws(Failure) -> Value?
        where Value.RawValue == String {
        guard let text = try string(name) else { return nil }
        guard let value = Value(rawValue: text) else {
            let options = Value.allCases.map(\.rawValue).joined(separator: ", ")
            throw Failure(message: "`\(name)` must be one of: \(options).")
        }
        return value
    }

    func integerChoice(_ name: String, _ options: [Int]) throws(Failure) -> Int? {
        guard let value = try integer(name) else { return nil }
        guard options.contains(value) else {
            throw Failure(message: "`\(name)` must be one of: \(options.map(String.init).joined(separator: ", ")).")
        }
        return value
    }

    func day(_ name: String) throws(Failure) -> PlaylistBuilderDay? {
        guard let text = try string(name) else { return nil }
        guard let day = PlaylistBuilderDay(iso: text) else { throw Failure(message: "`\(name)` must be a date as YYYY-MM-DD.") }
        return day
    }

    func minutes(_ name: String) throws(Failure) -> Int? {
        guard let value = try integer(name) else { return nil }
        guard (0...10_000).contains(value) else { throw Failure(message: "`\(name)` must be between 0 and 10000.") }
        return value
    }
}

enum PlaylistBuilderStateChoice: String, CaseIterable {
    case any
    case unplayed
    case inProgress = "in_progress"
    case played

    var state: PlaylistBuilderListeningState? {
        switch self {
        case .any: nil
        case .unplayed: .unplayed
        case .inProgress: .inProgress
        case .played: .played
        }
    }

    init(_ state: PlaylistBuilderListeningState?) {
        self = switch state {
        case nil: .any
        case .unplayed?: .unplayed
        case .inProgress?: .inProgress
        case .played?: .played
        }
    }
}

/// The lengths the smart playlist's Length chip offers.
enum PlaylistBuilderLengthChoice: String, CaseIterable {
    case any
    case under15 = "under_15"
    case under30 = "under_30"
    case under45 = "under_45"
    case under60 = "under_60"
    case over30 = "over_30"
    case over60 = "over_60"
    case over120 = "over_120"

    var minimumMinutes: Int? {
        switch self {
        case .over30: 30
        case .over60: 60
        case .over120: 120
        case .any, .under15, .under30, .under45, .under60: nil
        }
    }

    var maximumMinutes: Int? {
        switch self {
        case .under15: 15
        case .under30: 30
        case .under45: 45
        case .under60: 60
        case .any, .over30, .over60, .over120: nil
        }
    }
}

enum PlaylistBuilderDetailChoice: String, CaseIterable {
    case titles
    case snippets
}

enum PlaylistBuilderMessage {
    static let limitReached = "Limit reached. Propose now with what you have."
    static let repeatedCall = "This repeats your last call. Use the result you already have, or propose."
    static let stopped = "The listener stopped the request."
    static let unknownTool = "Unknown tool. Use only the tools you were given."
    static let argumentsNotObject = "The arguments must be a JSON object."
    static let repeatedArgument = "Each argument may appear only once."
    static let unknownCursor = "Unknown `cursor`. Pass the `more` value of an earlier answer from this tool."
    static let indexNotReady = "The search index is not ready. Use list_episodes instead."
    static let emptyQuery = "`query` needs at least one word."
    static let emptyName = "`name` must not be empty."
    static let unknownDraft = "Unknown draft id in `replaces`."
    static let emptyShows = "`shows` was empty. Leave it out for every show, or name show ids from list_shows."
    static let noValidEpisode = "No episode id was valid, so nothing was proposed. Use ids that tools returned."
    static let noValidShow = "No show id was valid, so nothing was proposed. Use ids from list_shows."

    static func unknownShow(_ id: String) -> String {
        isHandle(id, prefix: "s") ? "Unknown show id \(id). Use ids from list_shows." : "`shows` holds a value that is not a show id. Use ids from list_shows."
    }

    /// Only a rejected value in this shape is echoed back: any other could be library text the
    /// model copied out of a result.
    static func isHandle(_ text: String, prefix: Character) -> Bool {
        guard let number = Int(text.dropFirst()), number > 0 else { return false }
        return text == "\(prefix)\(number)"
    }

    static func draftLimit(_ limit: Int) -> String {
        "You already have \(limit) drafts. Replace one of them with `replaces`."
    }

    static func error(_ message: String) -> JSONValue {
        .object(["error": .string(message)])
    }

    static func stop(_ message: String) -> JSONValue {
        .object(["stop": .string(message)])
    }
}
