import Foundation
import OpenCastAnalysis
import SQLite3

/// A library cut built by the fixture kit, read as the playlist builder's tools read a
/// listener's library. Shows and episodes are referred to by their row numbers in the cut.
actor FixtureLibrary: PlaylistBuilderLibrary {
    typealias Show = PlaylistBuilderShow<Int>
    typealias Episode = PlaylistBuilderEpisode<Int, Int>
    typealias Page = PlaylistBuilderEpisodePage<Int, Int>
    typealias Query = PlaylistBuilderEpisodeQuery<Int>

    static let format = "playlist-builder-library/1"
    /// A description is cut again by the engine; this only bounds what leaves the database.
    static let maximumAboutCharacters = 4_000

    nonisolated let cut: String
    nonisolated let referenceDay: PlaylistBuilderDay
    /// Read-only and held for the life of the process, which runs one session and exits.
    private let database: OpaquePointer
    private let includesCategories: Bool
    private let exactDurations: Bool

    init(path: String, referenceDay: PlaylistBuilderDay?, includesCategories: Bool, exactDurations: Bool = false) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw AnalysisReplay.InputError(description: "cannot open library \(path)")
        }
        database = handle
        self.includesCategories = includesCategories
        self.exactDurations = exactDurations
        var meta: [String: String] = [:]
        for row in try Self.rows(handle, "SELECT key, value FROM meta", []) {
            if case .text(let key) = row[0], case .text(let value) = row[1] { meta[key] = value }
        }
        guard meta["format"] == Self.format, let stored = meta["reference_date"].flatMap(PlaylistBuilderDay.init(iso:)) else {
            throw AnalysisReplay.InputError(description: "not a \(Self.format) library")
        }
        cut = meta["cut"] ?? ""
        self.referenceDay = referenceDay ?? stored
    }

    // MARK: PlaylistBuilderLibrary

    func shows() async -> [Show] {
        let sql = """
            SELECT s.id, s.title, s.author, s.categories, s.language, s.about,
                   (SELECT count(*) FROM episodes e WHERE e.show_id = s.id),
                   (SELECT count(*) FROM episodes e WHERE e.show_id = s.id AND e.state = 'unplayed'),
                   (SELECT max(e.published_day) FROM episodes e WHERE e.show_id = s.id)
            FROM shows s ORDER BY s.id
            """
        return query(sql, []).map { row in
            var categories: [String] = []
            if includesCategories, let text = row[3].text, let parsed = try? JSONParser.parse(text) {
                categories = (parsed.arrayValue ?? []).compactMap(\.stringValue)
            }
            return Show(
                ref: row[0].integer ?? 0,
                title: row[1].text ?? "",
                author: row[2].text,
                categories: categories,
                language: row[4].text,
                episodeCount: row[6].integer ?? 0,
                unplayedCount: row[7].integer ?? 0,
                newest: row[8].text.flatMap(PlaylistBuilderDay.init(iso:)),
                about: String((row[5].text ?? "").prefix(Self.maximumAboutCharacters))
            )
        }
    }

    func episodes(_ query: Query) async -> Page {
        var filter = Filter(query)
        let order = switch query.sort {
        case .newest: "e.published_at IS NULL, e.published_at DESC, e.id"
        case .oldest: "e.published_at IS NULL, e.published_at, e.id"
        case .longest: "e.duration_seconds IS NULL, e.duration_seconds DESC, e.id"
        case .shortest: "e.duration_seconds IS NULL, e.duration_seconds, e.id"
        }
        let total = self.query("SELECT count(*) FROM episodes e WHERE \(filter.sql)", filter.values).first?[0].integer ?? 0
        let about = query.includesAbout ? "e.about" : "NULL"
        filter.values += [.integer(query.limit), .integer(query.offset)]
        let rows = self.query(
            "SELECT \(Self.columns), \(about) FROM episodes e WHERE \(filter.sql) ORDER BY \(order) LIMIT ? OFFSET ?",
            filter.values
        )
        return Page(rows: rows.map { episode($0, about: $0[6].text) }, total: total)
    }

    func search(_ text: String, _ query: Query) async -> Page? {
        let words = Self.words(text)
        guard !words.isEmpty else { return Page(rows: [], total: 0) }
        // Every word must be there; a word of three letters or more also matches as a prefix.
        let match = words.map { "\"\($0)\"" + ($0.count >= 3 ? "*" : "") }.joined(separator: " ")
        var filter = Filter(query)
        filter.sql = "episode_fts MATCH ? AND " + filter.sql
        filter.values.insert(.text(match), at: 0)
        let from = "FROM episode_fts JOIN episodes e ON e.id = episode_fts.rowid"
        let total = self.query("SELECT count(*) \(from) WHERE \(filter.sql)", filter.values).first?[0].integer ?? 0
        filter.values += [.integer(query.limit), .integer(query.offset)]
        let rows = self.query(
            """
            SELECT \(Self.columns), e.about, e.notes \(from) WHERE \(filter.sql)
            ORDER BY bm25(episode_fts, 8.0, 2.0, 1.0, 0.5), e.published_at DESC, e.id LIMIT ? OFFSET ?
            """,
            filter.values
        )
        return Page(
            rows: rows.map { episode($0, about: Self.snippet(about: $0[6].text ?? "", notes: $0[7].text ?? "", words: words)) },
            total: total
        )
    }

    func details(_ episodes: [Int]) async -> [Episode] {
        guard !episodes.isEmpty else { return [] }
        let marks = episodes.map { _ in "?" }.joined(separator: ",")
        let rows = query(
            "SELECT \(Self.columns), CASE WHEN e.about != '' THEN e.about ELSE e.notes END FROM episodes e WHERE e.id IN (\(marks))",
            episodes.map(Value.integer)
        )
        let found = Dictionary(rows.map { ($0[0].integer ?? 0, episode($0, about: $0[6].text)) }) { first, _ in first }
        return episodes.compactMap { found[$0] }
    }

    func playlists() async -> [PlaylistBuilderExistingPlaylist<Int>] {
        let showIDs = Dictionary(
            query("SELECT eval_key, id FROM shows", []).compactMap { row in row[0].text.flatMap { key in row[1].integer.map { (key, $0) } } }
        ) { first, _ in first }
        let rows = query(
            "SELECT p.name, p.kind, p.rule, (SELECT count(*) FROM playlist_items i WHERE i.playlist_id = p.id) FROM playlists p ORDER BY p.id",
            []
        )
        return rows.map { row in
            guard row[1].text == "smart", let rule = row[2].text.flatMap({ try? JSONParser.parse($0) }) else {
                return PlaylistBuilderExistingPlaylist(name: row[0].text ?? "", kind: .manual(episodeCount: row[3].integer ?? 0))
            }
            func shows(_ name: String) -> [Int]? {
                rule[name]?.arrayValue.map { $0.compactMap { $0.stringValue.flatMap { showIDs[$0] } } }
            }
            func integer(_ name: String) -> Int? {
                if case .number(.unsigned(let value))? = rule[name] { Int(exactly: value) } else { nil }
            }
            return PlaylistBuilderExistingPlaylist(name: row[0].text ?? "", kind: .smart(PlaylistBuilderSmartRule(
                shows: shows("shows"),
                priorityShows: shows("priority_shows") ?? [],
                state: rule["state"]?.stringValue.flatMap(PlaylistBuilderListeningState.init(rawValue:)),
                minimumMinutes: integer("min_minutes"),
                maximumMinutes: integer("max_minutes"),
                maximumAgeDays: integer("max_age_days"),
                sort: rule["sort"]?.stringValue.flatMap(PlaylistBuilderSort.init(rawValue:)) ?? .newest,
                limit: integer("limit")
            )))
        }
    }

    func preview(_ rule: PlaylistBuilderSmartRule<Int>, limit: Int) async -> Page {
        var filter = Filter(Query(
            shows: rule.shows,
            state: rule.state == .unplayed ? nil : rule.state,
            minimumMinutes: rule.minimumMinutes,
            maximumMinutes: rule.maximumMinutes,
            limit: limit
        ))
        if rule.state == .unplayed { filter.sql += " AND e.state != 'played'" }
        if let days = rule.maximumAgeDays {
            filter.sql += " AND e.published_day >= date(?, ?)"
            filter.values += [.text(referenceDay.iso), .text("-\(days) days")]
        }
        let matching = query("SELECT count(*) FROM episodes e WHERE \(filter.sql)", filter.values).first?[0].integer ?? 0
        var order = switch rule.sort {
        case .newest: "e.published_at IS NULL, e.published_at DESC, e.id"
        case .oldest: "e.published_at IS NULL, e.published_at, e.id"
        case .longest: "e.duration_seconds IS NULL, e.duration_seconds DESC, e.id"
        case .shortest: "e.duration_seconds IS NULL, e.duration_seconds, e.id"
        }
        if !rule.priorityShows.isEmpty {
            let ranks = rule.priorityShows.enumerated().map { "WHEN \($0.element) THEN \($0.offset)" }.joined(separator: " ")
            order = "CASE e.show_id \(ranks) ELSE \(rule.priorityShows.count) END, " + order
        }
        let shown = min(limit, rule.limit ?? limit)
        filter.values.append(.integer(shown))
        let rows = query("SELECT \(Self.columns), NULL FROM episodes e WHERE \(filter.sql) ORDER BY \(order) LIMIT ?", filter.values)
        return Page(rows: rows.map { episode($0, about: nil) }, total: min(matching, rule.limit ?? matching))
    }

    // MARK: Evaluation keys

    /// What a draft's references resolve to: the stable keys scoring joins on, never sent to a
    /// model. No member is named `key`: the recorder's verifier reads that name as a credential.
    func resolved(episodes: [Int]) -> [JSONValue] {
        guard !episodes.isEmpty else { return [] }
        let marks = episodes.map { _ in "?" }.joined(separator: ",")
        let rows = query(
            """
            SELECT e.id, e.eval_key, s.eval_key, e.title, e.published_day, e.duration_seconds, e.state
            FROM episodes e JOIN shows s ON s.id = e.show_id WHERE e.id IN (\(marks))
            """,
            episodes.map(Value.integer)
        )
        let found = Dictionary(rows.map { ($0[0].integer ?? 0, $0) }) { first, _ in first }
        return episodes.compactMap { id in
            guard let row = found[id] else { return nil }
            var members = [
                JSONMember("row", .integer(id)),
                JSONMember("eval_key", .string(row[1].text ?? "")),
                JSONMember("show_eval_key", .string(row[2].text ?? "")),
                JSONMember("title", .string(row[3].text ?? "")),
            ]
            if let day = row[4].text { members.append(JSONMember("date", .string(day))) }
            if let seconds = row[5].integer, seconds > 0 {
                members.append(JSONMember("minutes", .integer(seconds / 60)))
                members.append(JSONMember("duration_seconds", .integer(seconds)))
            }
            members.append(JSONMember("state", .string(row[6].text ?? "")))
            return .object(members)
        }
    }

    func resolved(shows: [Int]) -> [JSONValue] {
        guard !shows.isEmpty else { return [] }
        let marks = shows.map { _ in "?" }.joined(separator: ",")
        let rows = query("SELECT id, eval_key, title FROM shows WHERE id IN (\(marks))", shows.map(Value.integer))
        let found = Dictionary(rows.map { ($0[0].integer ?? 0, $0) }) { first, _ in first }
        return shows.compactMap { id in
            found[id].map { row in
                .object(["row": .integer(id), "eval_key": .string(row[1].text ?? ""), "title": .string(row[2].text ?? "")])
            }
        }
    }

    // MARK: Rows

    private static let columns = "e.id, e.show_id, e.title, e.published_day, e.duration_seconds, e.state"

    private func episode(_ row: [Value], about: String?) -> Episode {
        // The engine adds integer lengths unchanged. Replay converts its output back to
        // minutes only after summation, before either recording it or sending it.
        let length = row[4].integer.flatMap { $0 > 0 ? (exactDurations ? $0 : $0 / 60) : nil }
        return Episode(
            ref: row[0].integer ?? 0,
            show: row[1].integer ?? 0,
            title: row[2].text ?? "",
            day: row[3].text.flatMap(PlaylistBuilderDay.init(iso:)),
            minutes: length,
            state: row[5].text.flatMap(PlaylistBuilderListeningState.init(rawValue:)) ?? .unplayed,
            about: about.map { String($0.prefix(Self.maximumAboutCharacters)) }
        )
    }

    private struct Filter {
        var sql = "1"
        var values: [Value] = []

        init(_ query: Query) {
            if let shows = query.shows {
                sql += " AND e.show_id IN (\(shows.map { _ in "?" }.joined(separator: ",")))"
                values += shows.map(Value.integer)
            }
            if let state = query.state {
                sql += " AND e.state = ?"
                values.append(.text(state.rawValue))
            }
            if let after = query.publishedAfter {
                sql += " AND e.published_day >= ?"
                values.append(.text(after.iso))
            }
            if let before = query.publishedBefore {
                sql += " AND e.published_day < ?"
                values.append(.text(before.iso))
            }
            if let minimum = query.minimumMinutes {
                sql += " AND e.duration_seconds >= ?"
                values.append(.integer(minimum * 60))
            }
            if let maximum = query.maximumMinutes {
                sql += " AND e.duration_seconds < ?"
                values.append(.integer(maximum * 60))
            }
        }
    }

    static func words(_ text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The index holds no text to quote from, so the snippet is cut here: from a little before
    /// the first query word found in the description, else in the notes.
    static func snippet(about: String, notes: String, words: [String]) -> String {
        for text in [about, notes] {
            let matches = words.compactMap { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) }
            guard let first = matches.min(by: { $0.lowerBound < $1.lowerBound }) else { continue }
            let lead = text[..<first.lowerBound].suffix(60)
            guard lead.startIndex > text.startIndex else { return String(text.prefix(maximumAboutCharacters)) }
            let start = lead.firstIndex(of: " ").map { text.index(after: $0) } ?? lead.startIndex
            return "…" + String(text[start...].prefix(maximumAboutCharacters))
        }
        return about
    }

    // MARK: SQLite

    enum Value {
        case integer(Int)
        case text(String)
        case null

        var integer: Int? {
            if case .integer(let value) = self { value } else { nil }
        }

        var text: String? {
            if case .text(let value) = self { value } else { nil }
        }
    }

    /// A query that fails must not read as an empty library.
    private func query(_ sql: String, _ values: [Value]) -> [[Value]] {
        do {
            return try Self.rows(database, sql, values)
        } catch {
            fatalError("\(error)")
        }
    }

    private static func rows(_ database: OpaquePointer, _ sql: String, _ values: [Value]) throws -> [[Value]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw AnalysisReplay.InputError(description: "library query failed: \(String(cString: sqlite3_errmsg(database)))")
        }
        defer { sqlite3_finalize(statement) }
        // SQLite copies each bound string before the call returns.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .integer(let number): sqlite3_bind_int64(statement, index, Int64(number))
            case .text(let text): sqlite3_bind_text(statement, index, text, -1, transient)
            case .null: sqlite3_bind_null(statement, index)
            }
        }
        var rows: [[Value]] = []
        while true {
            let step = sqlite3_step(statement)
            guard step == SQLITE_ROW else {
                guard step == SQLITE_DONE else {
                    throw AnalysisReplay.InputError(description: "library query failed: \(String(cString: sqlite3_errmsg(database)))")
                }
                return rows
            }
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: .integer(Int(sqlite3_column_int64(statement, column)))
                case SQLITE_TEXT: .text(String(cString: sqlite3_column_text(statement, column)))
                default: .null
                }
            })
        }
    }
}
