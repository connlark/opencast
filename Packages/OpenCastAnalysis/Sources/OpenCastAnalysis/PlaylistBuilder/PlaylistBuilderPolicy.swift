/// The closed tool set. A declaration or a call under any other name is refused.
public enum PlaylistBuilderTool: String, Sendable, Hashable, CaseIterable {
    case listShows = "list_shows"
    case listEpisodes = "list_episodes"
    case searchEpisodes = "search_episodes"
    case getEpisodes = "get_episodes"
    case listPlaylists = "list_playlists"
    case proposePlaylist = "propose_playlist"
    case proposeSmartPlaylist = "propose_smart_playlist"

    var isProposal: Bool {
        self == .proposePlaylist || self == .proposeSmartPlaylist
    }
}

public struct PlaylistBuilderLimits: Sendable, Hashable {
    /// Sends for one request, resends included.
    public var maxTurns: Int
    public var maxToolCalls: Int
    public var maxRequestCharacters: Int
    public var maxDrafts: Int
    public var listShowsAboutCharacters: Int
    public var listShowsPageRows: Int
    public var listShowsMaxResultCharacters: Int
    public var listEpisodesDefaultRows: Int
    public var listEpisodesMaxRows: Int
    public var searchEpisodesDefaultRows: Int
    public var searchEpisodesMaxRows: Int
    public var snippetCharacters: Int
    public var getEpisodesMaxIDs: Int
    public var getEpisodesAboutCharacters: Int
    public var proposePlaylistMaxEpisodes: Int
    public var smartPreviewRows: Int
    public var listPlaylistsPageRows: Int
    public var maxResultCharacters: Int
    public var maxOutputTokens: Int
    public var perCallTimeoutSeconds: Int
    /// Input tokens the provider reports, summed over the session's turns.
    public var maxSessionInputTokens: Int

    /// Every key present once, a positive integer, and no other key: a misspelt cap must not
    /// read as no cap.
    public init(json: JSONValue) throws(PlaylistBuilderPolicyError) {
        guard case .object(let members) = json else { throw .limits }
        var unread = members.count
        func read(_ name: String) throws(PlaylistBuilderPolicyError) -> Int {
            guard case .number(.unsigned(let value))? = json[name], value > 0, let count = Int(exactly: value) else {
                throw .limits
            }
            unread -= 1
            return count
        }
        maxTurns = try read("max_turns")
        maxToolCalls = try read("max_tool_calls")
        maxRequestCharacters = try read("max_request_chars")
        maxDrafts = try read("max_drafts")
        listShowsAboutCharacters = try read("list_shows_about_chars")
        listShowsPageRows = try read("list_shows_page_rows")
        listShowsMaxResultCharacters = try read("list_shows_max_result_chars")
        listEpisodesDefaultRows = try read("list_episodes_default_rows")
        listEpisodesMaxRows = try read("list_episodes_max_rows")
        searchEpisodesDefaultRows = try read("search_episodes_default_rows")
        searchEpisodesMaxRows = try read("search_episodes_max_rows")
        snippetCharacters = try read("snippet_chars")
        getEpisodesMaxIDs = try read("get_episodes_max_ids")
        getEpisodesAboutCharacters = try read("get_episodes_about_chars")
        proposePlaylistMaxEpisodes = try read("propose_playlist_max_episodes")
        smartPreviewRows = try read("smart_preview_rows")
        listPlaylistsPageRows = try read("list_playlists_page_rows")
        maxResultCharacters = try read("max_result_chars")
        maxOutputTokens = try read("max_output_tokens")
        perCallTimeoutSeconds = try read("per_call_timeout_seconds")
        maxSessionInputTokens = try read("max_session_input_tokens")
        guard unread == 0 else { throw .limits }
    }
}

public enum PlaylistBuilderPolicyError: Error, Sendable, Hashable {
    case tools
    case limits
}

public struct PlaylistBuilderPolicy: Sendable, Hashable {
    /// `{{today}}` and `{{weekday}}` stand for the listener's date.
    public var instruction: String
    public var tools: [ConversationToolDeclaration]
    public var limits: PlaylistBuilderLimits

    /// `tools` is an array of `{name, description, parameters}`, each name one of
    /// ``PlaylistBuilderTool`` and none twice.
    public init(instruction: String, tools: JSONValue, limits: JSONValue) throws(PlaylistBuilderPolicyError) {
        guard case .array(let declarations) = tools, !declarations.isEmpty else { throw .tools }
        var seen = Set<String>()
        var parsed: [ConversationToolDeclaration] = []
        for declaration in declarations {
            guard let name = declaration["name"]?.stringValue, PlaylistBuilderTool(rawValue: name) != nil,
                  seen.insert(name).inserted,
                  let description = declaration["description"]?.stringValue,
                  let parameters = declaration["parameters"], case .object = parameters
            else {
                throw .tools
            }
            parsed.append(ConversationToolDeclaration(name: name, description: description, parameters: parameters))
        }
        self.instruction = instruction
        self.tools = parsed
        self.limits = try PlaylistBuilderLimits(json: limits)
    }

    func instruction(today: PlaylistBuilderDay) -> String {
        instruction.replacing("{{today}}", with: today.iso).replacing("{{weekday}}", with: today.weekdayName)
    }
}
