import OpenCastAnalysis

extension PlaylistBuilderSession {
    static func filled(
        _ call: PlaylistBuilderStepCall,
        from ran: PlaylistBuilderRanCall<PlaylistBuilderShowRef>?,
        in library: PlaylistBuilderAppLibrary?
    ) -> PlaylistBuilderStepCall {
        var call = call
        switch ran {
        case .episodes(let query, let search)?:
            var seen = Set<PlaylistBuilderShowRef>()
            call.search = search
            call.showTitles = query.shows.map { shows in
                shows.filter { seen.insert($0).inserted }.compactMap { library?.show($0)?.title }
            }
            call.state = query.state
            call.publishedAfter = query.publishedAfter
            call.publishedBefore = query.publishedBefore
            call.minimumMinutes = query.minimumMinutes
            call.maximumMinutes = query.maximumMinutes
            call.isLaterPage = query.offset > 0
        case .page(let offset)?:
            call.isLaterPage = offset > 0
        case nil:
            break
        }
        return call
    }

    static func state(of output: JSONValue) -> PlaylistBuilderStep.State {
        guard output["error"] == nil, output["stop"] == nil else {
            return .refused
        }
        return .finished(
            rows: output["rows"]?.arrayValue?.count ?? integer(output["accepted"]),
            total: integer(output["total"]) ?? integer(output["matches_now"])
        )
    }

    static func integer(_ value: JSONValue?) -> Int? {
        guard case .number(.unsigned(let count))? = value else {
            return nil
        }
        return Int(exactly: count)
    }
}
