import OpenCastAnalysis

extension PlaylistsRun {
    struct DurationTransport: ConversationTransport {
        let inner: any ConversationTransport
        let exact: Bool

        func send(_ request: ConversationTurnRequest) async throws(ConversationTurnError) -> ConversationTurnReply {
            guard exact else { return try await inner.send(request) }
            var adjusted = request
            adjusted.instruction += "\nEpisode duration_seconds and draft total_seconds are exact. Unknown lengths do not count toward the total. Use known lengths for time limits."
            adjusted.items = request.items.map { item in
                guard case .toolResult(var result) = item else { return item }
                result.output = Self.convert(result.output)
                return .toolResult(result)
            }
            return try await inner.send(adjusted)
        }

        static func convert(_ value: JSONValue) -> JSONValue {
            if case .array(let rows) = value { return .array(rows.map(convert)) }
            guard case .object(let members) = value else { return value }
            var result: [JSONMember] = []
            for member in members {
                if (member.key == "min" || member.key == "total_minutes"), case .number(let seconds) = member.value {
                    result.append(JSONMember(member.key == "min" ? "duration_seconds" : "total_seconds", member.value))
                    result.append(JSONMember(member.key, .double(seconds.doubleValue / 60)))
                } else {
                    result.append(JSONMember(member.key, convert(member.value)))
                }
            }
            return .object(result)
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
