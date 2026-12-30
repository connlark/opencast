/// One session. A later `run` continues the same conversation, with its handles and drafts.
public actor PlaylistBuilderRunEngine<Library: PlaylistBuilderLibrary> {
    public typealias ShowRef = Library.ShowRef
    public typealias EpisodeRef = Library.EpisodeRef
    public typealias Event = PlaylistBuilderEvent<ShowRef, EpisodeRef>
    public typealias Draft = PlaylistBuilderDraft<ShowRef, EpisodeRef>
    public typealias Result = PlaylistBuilderResult<ShowRef, EpisodeRef>

    enum Cursor: Sendable {
        case shows(offset: Int)
        case episodes(PlaylistBuilderEpisodeQuery<ShowRef>)
        case playlists(offset: Int)
    }

    struct ToolAnswer: Sendable {
        var output: JSONValue
        var draft: Draft?
        var replaced: String?
        var ran: PlaylistBuilderRanCall<ShowRef>?
    }

    let limits: PlaylistBuilderLimits
    let tools: [ConversationToolDeclaration]
    let instruction: String
    let modelID: String
    let thinking: String?
    let transport: any ConversationTransport
    let library: Library
    let clock: any AnalysisClock

    var drafts: [Draft] = []
    var items: [ConversationItem] = []
    var handles = PlaylistBuilderHandles<ShowRef, EpisodeRef>()
    /// What the model had been sent when it wrote the reply in hand: the only ids its calls can use.
    var delivered = PlaylistBuilderHandles<ShowRef, EpisodeRef>()
    var deliveredDrafts: Set<String> = []
    var cursors: [String: Cursor] = [:]
    var draftsMinted = 0
    var lastCallKey: String?
    var usage = ConversationUsage(input: 0, cached: 0, write: 0, output: 0, reasoning: 0)
    var turnIndex = 0
    /// Sends of the turn in hand, so a resumed send numbers on from the one that failed.
    var turnSends = 0
    var sends = 0
    var toolCalls = 0
    var droppedIDs = 0
    var boundLimit: PlaylistBuilderLimit?
    var timing = PlaylistBuilderTimeLimit.Request.inherit
    var durationIssue: PlaylistBuilderDurationIssue?
    private var pendingTimeLimit: PlaylistBuilderTimeLimit?
    private var running: Task<Void, Never>?
    private var resumable = false

    public init(
        policy: PlaylistBuilderPolicy,
        modelID: String,
        thinking: String?,
        today: PlaylistBuilderDay,
        transport: any ConversationTransport,
        library: Library,
        clock: any AnalysisClock = AnalysisSystemClock()
    ) {
        limits = policy.limits
        tools = policy.tools
        instruction = policy.instruction(today: today)
        self.modelID = modelID
        self.thinking = thinking
        self.transport = transport
        self.library = library
        self.clock = clock
    }

    /// Ends with `.finished`. `cancel()` or ending the stream early stops the run: nothing further
    /// is sent.
    public func run(_ request: String) -> AsyncStream<Event> {
        start(request)
    }

    /// Sends the conversation as it stands, with no new user item, and the request's sends and
    /// tool calls count on. Only after a run that failed with a failure that `allowsResume`:
    /// otherwise the stream finishes `.stopped` at once, as a `run` during another does.
    public func resume() -> AsyncStream<Event> {
        start(nil)
    }

    public func cancel() {
        running?.cancel()
    }

    /// `nil` resumes.
    private func start(_ request: String?) -> AsyncStream<Event> {
        let (events, continuation) = AsyncStream.makeStream(of: Event.self)
        guard running == nil, request != nil || resumable, !Task.isCancelled else {
            continuation.yield(.finished(result(.stopped)))
            continuation.finish()
            return events
        }
        resumable = false
        let task = Task {
            let emit: @Sendable (Event) -> Void = { continuation.yield($0) }
            let result = if let request { await drive(request, emit: emit) } else { await loop(emit: emit) }
            running = nil
            if case .failed(let failure) = result.outcome, failure.allowsResume { resumable = true }
            continuation.yield(.finished(result))
            continuation.finish()
        }
        running = task
        continuation.onTermination = { _ in task.cancel() }
        return events
    }

    func drive(_ request: String, emit: @Sendable (Event) -> Void) async -> Result {
        sends = 0
        toolCalls = 0
        turnSends = 0
        droppedIDs = 0
        boundLimit = nil
        durationIssue = nil
        let text = ConversationItem.userText(String(request.prefix(limits.maxRequestCharacters)))
        // A request that got no reply is replaced, so no provider is sent two typed turns in a row.
        if case .userText? = items.last {
            items[items.count - 1] = text
        } else {
            items.append(text)
        }
        return await loop(emit: emit)
    }

    private func loop(emit: @Sendable (Event) -> Void) async -> Result {
        while true {
            if Task.isCancelled { return result(.stopped) }
            guard canSend else {
                bind(sends >= limits.maxTurns ? .turns : .tokens)
                return result(drafts.isEmpty ? .capReached : .proposed)
            }
            let reply: ConversationTurnReply
            do throws(ConversationTurnError) {
                reply = try await sendTurn()
            } catch {
                return result(Task.isCancelled ? .stopped : .failed(error.failure))
            }
            if case .userText(let request) = items.last {
                let updated = PlaylistBuilderTimeLimit.parse(request, pending: pendingTimeLimit)
                if updated != timing || pendingTimeLimit != nil { lastCallKey = nil }
                timing = updated
                if case .bounded(let limit) = timing {
                    pendingTimeLimit = limit
                    if !drafts.isEmpty { durationIssue = .unverified }
                } else {
                    pendingTimeLimit = nil
                }
            }
            delivered = handles
            deliveredDrafts = Set(drafts.map(\.handle))
            let input = reply.usage?.input ?? estimatedInputTokens
            add(reply.usage ?? ConversationUsage(input: input, cached: 0, write: 0, output: 0, reasoning: 0))
            turnIndex += 1
            turnSends = 0
            items += reply.items.map(ConversationItem.model)
            emit(.turnFinished(progress))
            let calls = reply.items.count(where: { if case .toolCall = $0.content { true } else { false } })
            // The next turn's input is at least this one's, so it would reach the token cap too.
            let tokensLeft = UInt64(limits.maxSessionInputTokens) - min(usage.input, UInt64(limits.maxSessionInputTokens))
            let wrapUp: PlaylistBuilderLimit? = sends + 1 >= limits.maxTurns ? .turns : input >= tokensLeft ? .tokens : nil
            var answered = 0
            for item in reply.items {
                switch item.content {
                case .opaque:
                    break
                case .text(let text):
                    let shown = PlaylistBuilderText.scrubbed(text)
                    if !shown.isEmpty { emit(.modelText(shown)) }
                case .toolCall(let call):
                    // Every call gets a result, so the conversation stays one a provider accepts.
                    guard !Task.isCancelled else {
                        append(PlaylistBuilderMessage.stop(PlaylistBuilderMessage.stopped), for: call)
                        continue
                    }
                    emit(.toolStarted(call))
                    let answer = await answer(call, wrapUp: wrapUp)
                    append(answer.output, for: call)
                    answered += 1
                    emit(.toolFinished(call, output: answer.output, ran: answer.ran))
                    if let draft = answer.draft { emit(.drafted(draft, replacing: answer.replaced)) }
                }
            }
            if answered < calls { return result(.stopped) }
            if calls == 0 { return result(drafts.isEmpty ? .noProposal : .proposed) }
        }
    }

    private var canSend: Bool {
        sends < limits.maxTurns && usage.input < UInt64(limits.maxSessionInputTokens)
    }

    private func sendTurn() async throws(ConversationTurnError) -> ConversationTurnReply {
        var resent = false
        while true {
            sends += 1
            let request = ConversationTurnRequest(
                modelID: modelID,
                thinking: thinking,
                maxOutputTokens: limits.maxOutputTokens,
                timeoutSeconds: Double(limits.perCallTimeoutSeconds),
                instruction: instruction,
                tools: tools,
                items: items,
                turnIndex: turnIndex,
                sendIndex: turnSends
            )
            turnSends += 1
            do throws(ConversationTurnError) {
                return try await transport.send(request)
            } catch {
                if let billed = error.usage { add(billed) }
                guard error.failure.isTransient, !resent, canSend, !Task.isCancelled else { throw error }
                resent = true
                try? await clock.sleep(seconds: Double(analysisBackoffSeconds(attempt: 1)))
                if Task.isCancelled { throw error }
            }
        }
    }

    private func append(_ output: JSONValue, for call: ConversationToolCall) {
        items.append(.toolResult(ConversationToolResult(callID: call.id, name: call.name, output: output)))
    }

    private func add(_ turn: ConversationUsage) {
        func sum(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
            let (value, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? .max : value
        }
        usage = ConversationUsage(
            input: sum(usage.input, turn.input),
            cached: sum(usage.cached, turn.cached),
            write: sum(usage.write, turn.write),
            output: sum(usage.output, turn.output),
            reasoning: sum(usage.reasoning, turn.reasoning)
        )
    }

    /// For a reply that reports no usage: half the conversation's bytes, which is above any
    /// provider's token count for JSON text, so the token cap still binds.
    private var estimatedInputTokens: UInt64 {
        var bytes = instruction.utf8.count
        for tool in tools {
            bytes += tool.name.utf8.count + tool.description.utf8.count + JSONWriter.byteCount(tool.parameters)
        }
        for item in items {
            switch item {
            case .userText(let text): bytes += text.utf8.count
            case .model(let model): bytes += JSONWriter.byteCount(model.verbatim.json)
            case .toolResult(let result): bytes += JSONWriter.byteCount(result.output)
            }
        }
        return UInt64((bytes + 1) / 2)
    }

    private var progress: PlaylistBuilderProgress {
        PlaylistBuilderProgress(sends: sends, toolCalls: toolCalls, usage: usage)
    }

    private func result(_ outcome: PlaylistBuilderOutcome) -> Result {
        Result(outcome: outcome, drafts: drafts, limit: boundLimit, durationIssue: durationIssue, progress: progress, droppedIDs: droppedIDs)
    }

    func bind(_ limit: PlaylistBuilderLimit) {
        boundLimit = boundLimit ?? limit
    }

    func store(_ draft: Draft, replacing replaced: String?) {
        pendingTimeLimit = nil
        durationIssue = nil
        if let replaced, let index = drafts.firstIndex(where: { $0.handle == replaced }) {
            drafts[index] = draft
        } else {
            drafts.append(draft)
        }
    }
}
