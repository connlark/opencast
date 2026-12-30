import OpenCastAnalysis

extension PlaylistsRun {
    struct DurationTransport: ConversationTransport {
        let inner: any ConversationTransport
        let exact: Bool

        func send(_ request: ConversationTurnRequest) async throws(ConversationTurnError) -> ConversationTurnReply {
            if exact { return try await inner.send(request) }
            var adjusted = request
            adjusted.items = request.items.map { item in
                guard case .toolResult(var result) = item else { return item }
                result.output = Self.minutesOnly(result.output)
                return .toolResult(result)
            }
            return try await inner.send(adjusted)
        }

        static func minutesOnly(_ value: JSONValue) -> JSONValue {
            if case .array(let rows) = value { return .array(rows.map(minutesOnly)) }
            guard case .object(let members) = value else { return value }
            return .object(members.compactMap { member in
                if ["duration_seconds", "total_seconds", "known_seconds"].contains(member.key) { return nil }
                return JSONMember(member.key, minutesOnly(member.value))
            })
        }
    }

    private actor Inspection: ConversationTransport {
        var rows: [JSONValue] = []
        var total: JSONValue?

        func send(_ request: ConversationTurnRequest) throws(ConversationTurnError) -> ConversationTurnReply {
            let content: ConversationModelItem.Content
            if case .toolResult(let result) = request.items.last {
                if result.name == "list_episodes", let episodes = result.output["rows"]?.arrayValue {
                    rows = episodes
                    content = .toolCall(.init(id: "2", name: "propose_playlist", arguments: .object([
                        "episodes": .array(episodes.compactMap { $0["id"] }), "name": .string("Sample"), "note": .string("Sample"),
                    ])))
                } else {
                    total = result.output["total_seconds"] ?? result.output["total_minutes"]
                    content = .text("Done")
                }
            } else {
                content = .toolCall(.init(id: "1", name: "list_episodes", arguments: .object([
                    "limit": .integer(2), "min_minutes": .integer(1),
                ])))
            }
            return ConversationTurnReply(items: [.init(content, verbatim: .init(.null))], usage: nil)
        }
    }

    func inspectLibrary(_ library: FixtureLibrary, policy: PlaylistBuilderPolicy, exact: Bool, categories: Bool) async throws -> JSONValue {
        let probe = Inspection()
        let engine = Engine(
            policy: policy, modelID: "offline", thinking: nil, today: library.referenceDay,
            transport: DurationTransport(inner: probe, exact: exact), library: library
        )
        var resolved: [JSONValue] = []
        for await event in await engine.run("A short playlist") {
            if case .finished(let result) = event, case .manual(let ids) = result.drafts.last?.content {
                resolved = await library.resolved(episodes: ids)
            }
        }
        guard let total = await probe.total, !resolved.isEmpty else {
            throw AnalysisReplay.InputError(description: "offline playlist inspection failed")
        }
        let rows = await probe.rows
        return .object([
            "categories": .bool(categories), "date": .string(library.referenceDay.iso),
            "max_turns": .integer(policy.limits.maxTurns), "max_tool_calls": .integer(policy.limits.maxToolCalls),
            "max_session_input_tokens": .integer(policy.limits.maxSessionInputTokens),
            "duration": .string(exact ? "seconds" : "minutes"),
            "source_seconds": .array(resolved.compactMap { $0["duration_seconds"] }),
            "displayed": .array(rows.compactMap { $0[exact ? "duration_seconds" : "min"] }), "total": total,
        ])
    }
}
