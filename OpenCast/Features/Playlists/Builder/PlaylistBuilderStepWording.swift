import Foundation
import OpenCastAnalysis

nonisolated enum PlaylistBuilderStepWording {
    // Days are counted and written in GMT, so no time zone or clock change moves the day shown.
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    static func line(for step: PlaylistBuilderStep, today: PlaylistBuilderDay?) -> String {
        guard case .tool(let call) = step.kind else {
            return ""
        }
        guard case .finished(let rows, let total) = step.state,
              let words = finishedWords(call, rows: rows ?? 0, total: total)
        else {
            return runningWords(call.tool)
        }
        return PlaylistBuilderCopy.stepRow(words, filters: filters(call, today: today))
    }

    private static func runningWords(_ tool: PlaylistBuilderTool) -> String {
        switch tool {
        case .listShows: PlaylistBuilderCopy.readingShows
        case .listEpisodes: PlaylistBuilderCopy.listingEpisodes
        case .searchEpisodes: PlaylistBuilderCopy.searching
        case .getEpisodes: PlaylistBuilderCopy.lookingCloser
        case .listPlaylists: PlaylistBuilderCopy.checkingPlaylists
        case .proposePlaylist, .proposeSmartPlaylist: PlaylistBuilderCopy.drafting
        }
    }

    private static func finishedWords(_ call: PlaylistBuilderStepCall, rows: Int, total: Int?) -> String? {
        switch call.tool {
        case .listShows:
            call.isLaterPage ? PlaylistBuilderCopy.readMoreShows(rows) : PlaylistBuilderCopy.readShows(rows)
        case .listEpisodes:
            call.isLaterPage ? PlaylistBuilderCopy.listedMoreEpisodes(rows) : PlaylistBuilderCopy.listedEpisodes(rows)
        case .searchEpisodes:
            searchWords(call.search, count: total ?? rows)
        case .getEpisodes:
            PlaylistBuilderCopy.lookedCloser(rows)
        case .listPlaylists:
            call.isLaterPage ? PlaylistBuilderCopy.checkedMorePlaylists(rows) : PlaylistBuilderCopy.checkedPlaylists(rows)
        case .proposePlaylist, .proposeSmartPlaylist:
            call.draftName.map { PlaylistBuilderCopy.drafted($0) }
        }
    }

    private static func searchWords(_ search: String?, count: Int) -> String {
        guard let search, !search.isEmpty else {
            return PlaylistBuilderCopy.foundEpisodes(count)
        }
        return PlaylistBuilderCopy.foundEpisodes(count, for: search)
    }

    private static func filters(_ call: PlaylistBuilderStepCall, today: PlaylistBuilderDay?) -> [String] {
        [
            call.state.map { stateWords($0) },
            showWords(call.showTitles),
            lengthWords(minimum: call.minimumMinutes, maximum: call.maximumMinutes),
            dateWords(after: call.publishedAfter, before: call.publishedBefore, today: today),
        ]
        .compactMap { $0 }
    }

    private static func stateWords(_ state: PlaylistBuilderListeningState) -> String {
        switch state {
        case .unplayed: PlaylistBuilderCopy.unplayed
        case .inProgress: PlaylistBuilderCopy.inProgress
        case .played: PlaylistBuilderCopy.played
        }
    }

    private static func showWords(_ titles: [String]?) -> String? {
        guard let titles, let first = titles.first else {
            return nil
        }
        return titles.count == 1 ? PlaylistBuilderCopy.inShow(first) : PlaylistBuilderCopy.inShows(titles.count)
    }

    private static func lengthWords(minimum: Int?, maximum: Int?) -> String? {
        switch (minimum, maximum) {
        case let (minimum?, maximum?): PlaylistBuilderCopy.lengthBetween(minimum, maximum)
        case let (minimum?, nil): PlaylistBuilderCopy.lengthOrMore(minimum)
        case let (nil, maximum?): PlaylistBuilderCopy.lengthUnder(maximum)
        case (nil, nil): nil
        }
    }

    /// The lower bound is inclusive and the upper exclusive, so a range names the day before
    /// its upper bound, and "before" names the bound itself.
    private static func dateWords(
        after: PlaylistBuilderDay?,
        before: PlaylistBuilderDay?,
        today: PlaylistBuilderDay?
    ) -> String? {
        switch (after.flatMap { midnight(of: $0) }, before.flatMap { midnight(of: $0) }) {
        case let (start?, end?):
            let lastDay = calendar.date(byAdding: .day, value: -1, to: end) ?? end
            return PlaylistBuilderCopy.dateRange(from: written(start, today: today), to: written(lastDay, today: today))
        case let (start?, nil):
            return recency(since: start, today: today)
        case let (nil, end?):
            return PlaylistBuilderCopy.beforeDate(written(end, today: today))
        case (nil, nil):
            return nil
        }
    }

    private static func recency(since start: Date, today: PlaylistBuilderDay?) -> String {
        let elapsed = today
            .flatMap { midnight(of: $0) }
            .flatMap { calendar.dateComponents([.day], from: start, to: $0).day }
        return switch elapsed {
        case 0?: PlaylistBuilderCopy.fromToday
        case 1?: PlaylistBuilderCopy.sinceYesterday
        case let days? where (2...31).contains(days): PlaylistBuilderCopy.fromTheLastDays(days)
        default: PlaylistBuilderCopy.sinceDate(written(start, today: today))
        }
    }

    private static func midnight(of day: PlaylistBuilderDay) -> Date? {
        calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day))
    }

    private static func written(_ date: Date, today: PlaylistBuilderDay?) -> String {
        let style = Date.FormatStyle(timeZone: calendar.timeZone).month(.abbreviated).day()
        return date.formatted(calendar.component(.year, from: date) == today?.year ? style : style.year())
    }
}
