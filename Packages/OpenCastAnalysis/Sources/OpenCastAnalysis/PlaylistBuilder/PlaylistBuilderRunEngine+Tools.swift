extension PlaylistBuilderRunEngine {
    typealias Arguments = PlaylistBuilderArguments
    typealias Message = PlaylistBuilderMessage
    typealias Episode = PlaylistBuilderEpisode<ShowRef, EpisodeRef>

    /// `wrapUp` names the cap that makes the next send the last one, or leaves none: read tools
    /// then get the stop result, and a proposal still runs.
    func answer(_ call: ConversationToolCall, wrapUp: PlaylistBuilderLimit?) async -> ToolAnswer {
        guard let tool = PlaylistBuilderTool(rawValue: call.name), tools.contains(where: { $0.name == call.name }) else {
            return ToolAnswer(output: Message.error(Message.unknownTool))
        }
        guard case .object(let members) = call.arguments else {
            return ToolAnswer(output: Message.error(Message.argumentsNotObject))
        }
        guard Set(members.map(\.key)).count == members.count else {
            return ToolAnswer(output: Message.error(Message.repeatedArgument))
        }
        let key = call.name + JSONWriter.string(call.arguments.sortedKeys())
        guard key != lastCallKey else { return ToolAnswer(output: Message.stop(Message.repeatedCall)) }
        lastCallKey = key
        if !tool.isProposal, let limit = wrapUp ?? (toolCalls >= limits.maxToolCalls ? .toolCalls : nil) {
            bind(limit)
            return ToolAnswer(output: Message.stop(Message.limitReached))
        }
        toolCalls += 1
        let arguments = Arguments(members: members)
        let committed = handles
        do throws(PlaylistBuilderArgumentError) {
            switch tool {
            case .listShows: return try await listShows(arguments)
            case .listEpisodes: return try await listEpisodes(arguments)
            case .searchEpisodes: return try await searchEpisodes(arguments)
            case .getEpisodes: return ToolAnswer(output: try await getEpisodes(arguments))
            case .listPlaylists: return try await listPlaylists(arguments)
            case .proposePlaylist: return try proposePlaylist(arguments)
            case .proposeSmartPlaylist: return try await proposeSmartPlaylist(arguments)
            }
        } catch {
            handles = committed
            return ToolAnswer(output: Message.error(error.message))
        }
    }

    // MARK: Reading

    private func listShows(_ arguments: Arguments) async throws(PlaylistBuilderArgumentError) -> ToolAnswer {
        var offset = 0
        if let cursor = try arguments.string("cursor") {
            guard case .shows(let stored)? = cursors[cursor] else { throw .init(message: Message.unknownCursor) }
            offset = stored
        }
        let shows = await library.shows()
        let page = fitted(shows.dropFirst(offset).prefix(limits.listShowsPageRows), within: limits.listShowsMaxResultCharacters) { row($0) }
        var members = [JSONMember("rows", .array(page))]
        if offset + page.count < shows.count {
            members.append(JSONMember("more", .string(mint(.shows(offset: offset + page.count)))))
        }
        return ToolAnswer(output: .object(members), ran: .page(offset: offset))
    }

    private func listEpisodes(_ arguments: Arguments) async throws(PlaylistBuilderArgumentError) -> ToolAnswer {
        var query: PlaylistBuilderEpisodeQuery<ShowRef>
        if let cursor = try arguments.string("cursor") {
            guard case .episodes(let stored)? = cursors[cursor] else { throw .init(message: Message.unknownCursor) }
            query = stored
        } else {
            query = try filters(arguments, defaultRows: limits.listEpisodesDefaultRows, maxRows: limits.listEpisodesMaxRows)
            query.sort = try arguments.choice("sort", PlaylistBuilderSort.self) ?? .newest
            query.includesAbout = try arguments.choice("detail", PlaylistBuilderDetailChoice.self) == .snippets
        }
        let found = await library.episodes(query)
        let about = query.includesAbout ? limits.snippetCharacters : nil
        let page = fitted(found.rows.prefix(query.limit), within: limits.maxResultCharacters) { row($0, aboutCharacters: about) }
        var members = [JSONMember("rows", .array(page)), JSONMember("total", .integer(found.total))]
        members += try appliedLimit(arguments, query)
        if query.offset + page.count < found.total, !page.isEmpty {
            var next = query
            next.offset += page.count
            members.append(JSONMember("more", .string(mint(.episodes(next)))))
        }
        return ToolAnswer(output: .object(members), ran: .episodes(query, search: nil))
    }

    private func searchEpisodes(_ arguments: Arguments) async throws(PlaylistBuilderArgumentError) -> ToolAnswer {
        let text = try arguments.requiredString("query")
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { throw .init(message: Message.emptyQuery) }
        var query = try filters(arguments, defaultRows: limits.searchEpisodesDefaultRows, maxRows: limits.searchEpisodesMaxRows)
        query.includesAbout = true
        guard let found = await library.search(text, query) else { return ToolAnswer(output: Message.error(Message.indexNotReady)) }
        let page = fitted(found.rows.prefix(query.limit), within: limits.maxResultCharacters) { row($0, aboutCharacters: limits.snippetCharacters) }
        return ToolAnswer(
            output: .object([JSONMember("rows", .array(page)), JSONMember("total", .integer(found.total))] + (try appliedLimit(arguments, query))),
            ran: .episodes(query, search: PlaylistBuilderText.scrubbed(text))
        )
    }

    private func getEpisodes(_ arguments: Arguments) async throws(PlaylistBuilderArgumentError) -> JSONValue {
        guard let ids = try arguments.strings("ids") else { throw .init(message: "`ids` is required.") }
        var dropped: [JSONValue] = []
        var refs: [EpisodeRef] = []
        for id in ids {
            if let episode = delivered.episodes[id], refs.count < limits.getEpisodesMaxIDs {
                refs.append(episode.ref)
            } else {
                let reason = delivered.episodes[id] == nil ? "unknown id" : "over the limit of \(limits.getEpisodesMaxIDs) ids a call"
                dropped.append(Self.dropped(id, reason, from: "ids", prefix: "e"))
            }
        }
        let found = await library.details(refs)
        let page = fitted(found, within: limits.maxResultCharacters) { row($0, aboutCharacters: limits.getEpisodesAboutCharacters) }
        var members = [JSONMember("rows", .array(page))]
        if page.count < found.count {
            members.append(JSONMember("cut", .string("The answer was too long. Ask again for the ids that are missing.")))
        }
        if !dropped.isEmpty { members.append(JSONMember("dropped", .array(dropped))) }
        return .object(members)
    }

    private func listPlaylists(_ arguments: Arguments) async throws(PlaylistBuilderArgumentError) -> ToolAnswer {
        var offset = 0
        if let cursor = try arguments.string("cursor") {
            guard case .playlists(let stored)? = cursors[cursor] else { throw .init(message: Message.unknownCursor) }
            offset = stored
        }
        let playlists = await library.playlists()
        let page = fitted(playlists.dropFirst(offset).prefix(limits.listPlaylistsPageRows), within: limits.maxResultCharacters) { row($0) }
        var members = [JSONMember("rows", .array(page))]
        if offset + page.count < playlists.count {
            members.append(JSONMember("more", .string(mint(.playlists(offset: offset + page.count)))))
        }
        return ToolAnswer(output: .object(members), ran: .page(offset: offset))
    }

    private func filters(
        _ arguments: Arguments,
        defaultRows: Int,
        maxRows: Int
    ) throws(PlaylistBuilderArgumentError) -> PlaylistBuilderEpisodeQuery<ShowRef> {
        var shows: [ShowRef]?
        if let ids = try arguments.strings("shows"), !ids.isEmpty {
            var refs: [ShowRef] = []
            for id in ids {
                guard let ref = delivered.shows[id] else { throw .init(message: Message.unknownShow(id)) }
                refs.append(ref)
            }
            shows = refs
        }
        return PlaylistBuilderEpisodeQuery(
            shows: shows,
            state: try arguments.choice("state", PlaylistBuilderStateChoice.self)?.state,
            publishedAfter: try arguments.day("published_after"),
            publishedBefore: try arguments.day("published_before"),
            minimumMinutes: try arguments.minutes("min_minutes"),
            maximumMinutes: try arguments.minutes("max_minutes"),
            limit: min(max(try arguments.integer("limit") ?? defaultRows, 1), maxRows)
        )
    }

    private func appliedLimit(
        _ arguments: Arguments,
        _ query: PlaylistBuilderEpisodeQuery<ShowRef>
    ) throws(PlaylistBuilderArgumentError) -> [JSONMember] {
        guard try arguments.string("cursor") == nil, let asked = try arguments.integer("limit"), asked > query.limit else { return [] }
        return [JSONMember("limit", .integer(query.limit))]
    }

    // MARK: Proposing

    private func proposePlaylist(_ arguments: Arguments) throws(PlaylistBuilderArgumentError) -> ToolAnswer {
        let name = try draftName(arguments)
        let note = PlaylistBuilderText.scrubbed(try arguments.requiredString("note"))
        guard let ids = try arguments.strings("episodes") else { throw .init(message: "`episodes` is required.") }
        let replaced = try replacedDraft(arguments)
        var dropped: [JSONValue] = []
        var seen = Set<String>()
        var refs: [EpisodeRef] = []
        var seconds = 0.0
        var unknownLengths = 0
        for id in ids {
            guard let episode = delivered.episodes[id] else {
                dropped.append(Self.dropped(id, "unknown id", from: "episodes", prefix: "e"))
                continue
            }
            guard seen.insert(id).inserted else {
                dropped.append(Self.dropped(id, "repeated", from: "episodes", prefix: "e"))
                continue
            }
            guard refs.count < limits.proposePlaylistMaxEpisodes else {
                dropped.append(Self.dropped(id, "over the limit of \(limits.proposePlaylistMaxEpisodes) episodes", from: "episodes", prefix: "e"))
                continue
            }
            refs.append(episode.ref)
            if let duration = episode.durationSeconds {
                seconds += duration
            } else {
                unknownLengths += 1
            }
        }
        droppedIDs += dropped.count
        guard !refs.isEmpty else {
            return ToolAnswer(output: .object([
                JSONMember("error", .string(Message.noValidEpisode)),
                JSONMember("dropped", .array(dropped)),
            ]))
        }
        var members = [JSONMember("accepted", .integer(refs.count))]
        if unknownLengths > 0 {
            members.append(JSONMember("known_seconds", Self.number(seconds)))
            members.append(JSONMember("unknown_length", .integer(unknownLengths)))
        } else {
            members.append(JSONMember("total_seconds", Self.number(seconds)))
            members.append(JSONMember("total_minutes", Self.number(seconds / 60)))
        }
        members.append(JSONMember("dropped", .array(dropped)))
        let timeLimit = timeLimit(replacing: replaced)
        if let timeLimit, unknownLengths > 0 || !timeLimit.allows(seconds) {
            durationIssue = unknownLengths > 0 ? .unknownLength : .tooLong
            let retry = replaced.map { "Keep replacing \($0)." } ?? "Omit replaces."
            let error = "No draft created. Propose again with known lengths totaling \(timeLimit.requirement). \(retry)"
            members.append(JSONMember("error", .string(error)))
            return ToolAnswer(output: .object(members))
        }
        let draft = mintDraft(name: name, note: note, content: .manual(refs), replacing: replaced, timeLimit: timeLimit)
        members.insert(JSONMember("draft", .string(draft.handle)), at: 0)
        return ToolAnswer(output: .object(members), draft: draft, replaced: replaced)
    }

    private func proposeSmartPlaylist(_ arguments: Arguments) async throws(PlaylistBuilderArgumentError) -> ToolAnswer {
        let replaced = try replacedDraft(arguments)
        if let timeLimit = timeLimit(replacing: replaced) {
            durationIssue = .smartRule
            throw .init(message: "A smart rule cannot limit total time. Use propose_playlist with known lengths totaling \(timeLimit.requirement).")
        }
        let name = try draftName(arguments)
        let note = PlaylistBuilderText.scrubbed(try arguments.requiredString("note"))
        guard let state = try arguments.choice("state", PlaylistBuilderStateChoice.self) else {
            throw .init(message: "`state` is required.")
        }
        guard let sort = try arguments.choice("sort", PlaylistBuilderSort.self) else { throw .init(message: "`sort` is required.") }
        let length = try arguments.choice("length", PlaylistBuilderLengthChoice.self) ?? .any
        let age = try arguments.integerChoice("max_age_days", [7, 14, 30, 90, 365])
        let limit = try arguments.integerChoice("limit", [10, 25, 50, 100])
        var dropped: [JSONValue] = []
        var shows: [ShowRef]?
        if let ids = try arguments.strings("shows") {
            // Naming shows and keeping none must never turn into every show.
            guard !ids.isEmpty else { throw .init(message: Message.emptyShows) }
            let kept = resolveShows(ids, from: "shows", among: nil, dropped: &dropped)
            guard !kept.isEmpty else {
                droppedIDs += dropped.count
                return ToolAnswer(output: .object([
                    JSONMember("error", .string(Message.noValidShow)),
                    JSONMember("dropped", .array(dropped)),
                ]))
            }
            shows = kept
        }
        let priority = resolveShows(try arguments.strings("priority_shows") ?? [], from: "priority_shows", among: shows, dropped: &dropped)
        droppedIDs += dropped.count
        let rule = PlaylistBuilderSmartRule(
            shows: shows,
            priorityShows: priority,
            state: state.state,
            minimumMinutes: length.minimumMinutes,
            maximumMinutes: length.maximumMinutes,
            maximumAgeDays: age,
            sort: sort,
            limit: limit
        )
        let preview = await library.preview(rule, limit: limits.smartPreviewRows)
        let draft = mintDraft(name: name, note: note, content: .smart(rule), replacing: replaced)
        let first = fitted(preview.rows.prefix(limits.smartPreviewRows), within: limits.maxResultCharacters) { row($0, aboutCharacters: nil) }
        return ToolAnswer(
            output: .object([
                JSONMember("draft", .string(draft.handle)),
                JSONMember("matches_now", .integer(preview.total)),
                JSONMember("first", .array(first)),
                JSONMember("dropped", .array(dropped)),
            ]),
            draft: draft,
            replaced: replaced
        )
    }

    private func resolveShows(_ ids: [String], from argument: String, among allowed: [ShowRef]?, dropped: inout [JSONValue]) -> [ShowRef] {
        var seen = Set<String>()
        var refs: [ShowRef] = []
        for id in ids {
            guard let ref = delivered.shows[id] else {
                dropped.append(Self.dropped(id, "unknown id", from: argument, prefix: "s"))
                continue
            }
            guard seen.insert(id).inserted else {
                dropped.append(Self.dropped(id, "repeated", from: argument, prefix: "s"))
                continue
            }
            guard allowed?.contains(ref) ?? true else {
                dropped.append(Self.dropped(id, "not among `shows`", from: argument, prefix: "s"))
                continue
            }
            refs.append(ref)
        }
        return refs
    }

    private func draftName(_ arguments: Arguments) throws(PlaylistBuilderArgumentError) -> String {
        let name = PlaylistBuilderText.scrubbed(try arguments.requiredString("name"))
        guard !name.isEmpty else { throw .init(message: Message.emptyName) }
        return name
    }

    /// A proposal either replaces a standing draft or needs room for one more.
    private func replacedDraft(_ arguments: Arguments) throws(PlaylistBuilderArgumentError) -> String? {
        guard let replaced = try arguments.string("replaces") else {
            guard drafts.count < limits.maxDrafts else { throw .init(message: Message.draftLimit(limits.maxDrafts)) }
            return nil
        }
        guard deliveredDrafts.contains(replaced), drafts.contains(where: { $0.handle == replaced }) else {
            throw .init(message: Message.unknownDraft)
        }
        return replaced
    }

    private func timeLimit(replacing handle: String?) -> PlaylistBuilderTimeLimit? {
        switch timing {
        case .inherit: handle.flatMap { id in drafts.first { $0.handle == id }?.timeLimit }
        case .flexible: nil
        case .bounded(let limit): limit
        }
    }

    private func mintDraft(
        name: String, note: String, content: Draft.Content, replacing replaced: String?, timeLimit: PlaylistBuilderTimeLimit? = nil
    ) -> Draft {
        draftsMinted += 1
        let draft = Draft(handle: "d\(draftsMinted)", name: name, note: note, content: content, timeLimit: timeLimit)
        store(draft, replacing: replaced)
        return draft
    }

    private func mint(_ cursor: Cursor) -> String {
        let handle = "c\(cursors.count + 1)"
        cursors[handle] = cursor
        return handle
    }

    // MARK: Rendering

    /// The leading rows whose JSON fits in `characters`, and always the first, its text cut if it
    /// alone does not fit. A later row that does not fit is never sent, so the handles its
    /// rendering minted are taken back.
    private func fitted<Row>(_ rows: some Sequence<Row>, within characters: Int, _ render: (Row) -> JSONValue) -> [JSONValue] {
        var used = 0
        var kept: [JSONValue] = []
        for row in rows {
            let before = handles
            var rendered = render(row)
            if kept.isEmpty { rendered = Self.shortened(rendered, toFit: characters - 1) }
            used += JSONWriter.string(rendered).count + 1
            if used > characters, !kept.isEmpty {
                handles = before
                break
            }
            kept.append(rendered)
        }
        return kept
    }

    /// Cuts the row's longest text at a word until its JSON fits; ids, dates and counts stay whole.
    private static func shortened(_ row: JSONValue, toFit characters: Int) -> JSONValue {
        guard case .object(var members) = row else { return row }
        var length = JSONWriter.string(row).count
        while length > characters {
            let texts = members.indices.filter {
                ["title", "author", "about", "name", "language"].contains(members[$0].key) && members[$0].value.stringValue?.isEmpty == false
            }
            guard let longest = texts.max(by: { (members[$0].value.stringValue?.count ?? 0) < (members[$1].value.stringValue?.count ?? 0) }),
                  let text = members[longest].value.stringValue
            else {
                break
            }
            let kept = text.count - (length - characters) - 1
            members[longest].value = .string(kept > 0 ? PlaylistBuilderText.cut(text, to: kept) : "")
            length = JSONWriter.string(.object(members)).count
        }
        return .object(members)
    }

    private func row(_ show: PlaylistBuilderShow<ShowRef>) -> JSONValue {
        var members = [
            JSONMember("id", .string(handles.handle(forShow: show.ref))),
            JSONMember("title", .string(PlaylistBuilderText.scrubbed(show.title))),
        ]
        if let author = show.author.map(PlaylistBuilderText.scrubbed), !author.isEmpty {
            members.append(JSONMember("author", .string(author)))
        }
        let categories = show.categories.map(PlaylistBuilderText.scrubbed).filter { !$0.isEmpty }
        if !categories.isEmpty { members.append(JSONMember("categories", .array(categories.map(JSONValue.string)))) }
        if let language = show.language.map(PlaylistBuilderText.scrubbed), !language.isEmpty {
            members.append(JSONMember("language", .string(language)))
        }
        members.append(JSONMember("episodes", .integer(show.episodeCount)))
        members.append(JSONMember("unplayed", .integer(show.unplayedCount)))
        if let newest = show.newest { members.append(JSONMember("newest", .string(newest.iso))) }
        members.append(JSONMember("about", .string(PlaylistBuilderText.cut(show.about, to: limits.listShowsAboutCharacters))))
        return .object(members)
    }

    private static func number(_ value: Double) -> JSONValue {
        Int(exactly: value).map(JSONValue.integer) ?? .double(value)
    }

    private func row(_ episode: Episode, aboutCharacters: Int?) -> JSONValue {
        var members = [
            JSONMember("id", .string(handles.handle(forEpisode: episode.ref, durationSeconds: episode.durationSeconds))),
            JSONMember("show", .string(handles.handle(forShow: episode.show))),
            JSONMember("title", .string(PlaylistBuilderText.scrubbed(episode.title))),
        ]
        if let day = episode.day { members.append(JSONMember("date", .string(day.iso))) }
        if let seconds = episode.durationSeconds {
            members.append(JSONMember("duration_seconds", Self.number(seconds)))
            members.append(JSONMember("min", Self.number(seconds / 60)))
        }
        members.append(JSONMember("state", .string(episode.state.rawValue)))
        if let aboutCharacters, let about = episode.about.map({ PlaylistBuilderText.cut($0, to: aboutCharacters) }), !about.isEmpty {
            members.append(JSONMember("about", .string(about)))
        }
        return .object(members)
    }

    private func row(_ playlist: PlaylistBuilderExistingPlaylist<ShowRef>) -> JSONValue {
        var members = [JSONMember("name", .string(PlaylistBuilderText.scrubbed(playlist.name)))]
        switch playlist.kind {
        case .manual(let episodeCount):
            members.append(JSONMember("kind", .string("manual")))
            members.append(JSONMember("episodes", .integer(episodeCount)))
        case .smart(let rule):
            members.append(JSONMember("kind", .string("smart")))
            var clauses: [JSONMember] = []
            if let shows = rule.shows {
                clauses.append(JSONMember("shows", .array(shows.map { .string(handles.handle(forShow: $0)) })))
            }
            if !rule.priorityShows.isEmpty {
                clauses.append(JSONMember("priority_shows", .array(rule.priorityShows.map { .string(handles.handle(forShow: $0)) })))
            }
            clauses.append(JSONMember("state", .string(PlaylistBuilderStateChoice(rule.state).rawValue)))
            if let minimum = rule.minimumMinutes { clauses.append(JSONMember("min_minutes", .integer(minimum))) }
            if let maximum = rule.maximumMinutes { clauses.append(JSONMember("max_minutes", .integer(maximum))) }
            if let age = rule.maximumAgeDays { clauses.append(JSONMember("max_age_days", .integer(age))) }
            clauses.append(JSONMember("sort", .string(rule.sort.rawValue)))
            if let limit = rule.limit { clauses.append(JSONMember("limit", .integer(limit))) }
            members.append(JSONMember("rule", .object(clauses)))
        }
        return .object(members)
    }

    private static func dropped(_ id: String, _ reason: String, from argument: String, prefix: Character) -> JSONValue {
        Message.isHandle(id, prefix: prefix)
            ? .object(["id": .string(id), "reason": .string(reason)])
            : .object(["argument": .string(argument), "reason": .string(reason)])
    }
}
