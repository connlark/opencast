import Foundation
import Observation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import SwiftData

@Observable
final class PlaylistBuilderSession {
    typealias Engine = PlaylistBuilderRunEngine<PlaylistBuilderAppLibrary>

    nonisolated enum Activity: Equatable, Sendable {
        case idle
        case checkingKey
        case running
        case stopping
    }

    nonisolated enum Ending: Equatable, Sendable {
        case proposed
        case noProposal
        case stopped
        case limitReached(PlaylistBuilderLimit)
        case failed(ConversationFailure)
        case keyRequired(AnalysisKeyRequiredReason)
        case freeTierKey
        case keyCheckInconclusive
        case consentRequired
        case providerChanged
        /// Off on this build, no usable builder policy, or no transport or day to start from.
        case unavailable
    }

    nonisolated enum EndOfConversation: Equatable, Sendable {
        case budgetSpent
        case freeTierKey
        case keyChanged
        case keyRejected
        case unsendable
        case saved
        case dataDeleted
    }

    private(set) var provider: AnalysisProvider?
    private(set) var modelID: String?
    private(set) var modelLabel: String?
    private(set) var requestCharacterLimit = 0
    private(set) var today: PlaylistBuilderDay?
    private(set) var activity = Activity.idle
    private(set) var requests: [PlaylistBuilderSessionRequest] = []
    private(set) var steps: [PlaylistBuilderStep] = []
    private(set) var drafts: [PlaylistBuilderSessionDraft] = []
    private(set) var ending: Ending?
    private(set) var canContinue = false
    private(set) var waitingSince: Date?
    private(set) var endOfConversation: EndOfConversation?
    private(set) var keyChange: AnalysisKeyRequiredReason?
    var saveErrorMessage: String?

    @ObservationIgnored let dependencies: PlaylistBuilderSessionDependencies
    @ObservationIgnored private let runID = UUID()
    @ObservationIgnored private var engine: Engine?
    @ObservationIgnored private var appLibrary: PlaylistBuilderAppLibrary?
    @ObservationIgnored private var recorder: PlaylistBuilderRunRecorder?
    @ObservationIgnored private var keyDigest: Data?
    @ObservationIgnored private var maxSessionInputTokens: Int?
    @ObservationIgnored private var keyCheck: Task<Void, Never>?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var dropsRecords = false
    @ObservationIgnored private var usageRetryContext: ModelContext?
    @ObservationIgnored private var isContinuation = false
    @ObservationIgnored private var lastRequestLaunched = false
    @ObservationIgnored private var outcomes: [PlaylistBuilderRequestOutcome] = []
    @ObservationIgnored private var requestToolCalls: [PlaylistBuilderTool: Int] = [:]
    @ObservationIgnored private var savedKind: PlaylistBuilderSavedKind?
    @ObservationIgnored private var runningStepIndex: Int?
    @ObservationIgnored private var proposalStepIndex: Int?
    @ObservationIgnored private var proposedMatches: Int?
    /// The notes of the reply in hand; `nil` once it called a tool.
    @ObservationIgnored private var finalReplyNotes: [String]?
    @ObservationIgnored private var editedDraftIDs: Set<String> = []

    init(_ dependencies: PlaylistBuilderSessionDependencies) {
        self.dependencies = dependencies
    }

    func prepare(modelContext: ModelContext) {
        guard dependencies.isEnabled else {
            ending = .unavailable
            return
        }
        guard activity == .idle, engine == nil, !isClosed else {
            return
        }
        let selection = dependencies.selection
        let snapshot = dependencies.policy.snapshot
        let presences = dependencies.keys.presences
        let eligible = selection.eligibleProviders(for: .playlistBuilder, presences: presences, snapshot: snapshot)
        guard !eligible.isEmpty else {
            publish(provider: nil, model: nil)
            return
        }
        selection.loadChoice(for: .playlistBuilder, modelContext: modelContext)
        guard let active = dependencies.policy.playlistBuilder() else {
            publish(provider: nil, model: nil)
            ending = .unavailable
            return
        }
        publish(
            provider: selection.effectiveProvider(for: .playlistBuilder, presences: presences, snapshot: snapshot),
            model: selection.effectiveModel(for: .playlistBuilder, presences: presences, snapshot: snapshot)
        )
        requestCharacterLimit = active.policy.limits.maxRequestCharacters
        guard let provider else {
            return
        }
        if !dependencies.consent.isGranted(provider, modelContext: modelContext) {
            ending = .consentRequired
        } else if ending == .consentRequired {
            ending = nil
        }
    }

    func grantConsent(modelContext: ModelContext) {
        guard dependencies.isEnabled, !isClosed, let provider else {
            return
        }
        dependencies.consent.grant(provider, modelContext: modelContext)
        if ending == .consentRequired, dependencies.consent.isGranted(provider) {
            ending = nil
        }
    }

    func send(_ request: String, modelContext: ModelContext) {
        guard activity == .idle, !isClosed, endOfConversation == nil,
              !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return
        }
        accept(request)
        ending = nil
        canContinue = false
        stopRequested = false
        guard let engine else {
            open(with: request, modelContext: modelContext)
            return
        }
        guard consentStands else {
            return end(.consentRequired)
        }
        launch(engine, request: request, modelContext: modelContext)
    }

    /// Refused for withdrawn consent, it leaves `canContinue` set so a grant can run it.
    func continueRequest(modelContext: ModelContext) {
        guard activity == .idle, !isClosed, endOfConversation == nil, canContinue, let engine else {
            return
        }
        stopRequested = false
        guard consentStands else {
            return end(.consentRequired)
        }
        ending = nil
        if let last = requests.indices.last {
            requests[last].ending = nil
        }
        canContinue = false
        launch(engine, request: nil, modelContext: modelContext)
    }

    /// `stopping` holds until the run's `.finished` arrives: the engine answers a request sent
    /// before then `.stopped` at once.
    func stop() {
        guard activity == .checkingKey || activity == .running else {
            return
        }
        stopRequested = true
        activity = .stopping
        keyCheck?.cancel()
        if let engine {
            Task { await engine.cancel() }
        }
    }

    func close() {
        isClosed = true
        stop()
        // A run still in flight records again when it ends.
        if activity == .idle, let usageRetryContext {
            recordUsage(modelContext: usageRetryContext)
        }
    }

    /// Ends the session for good and drops its drafts and its usage and summary writes: their data
    /// is gone.
    func endForDataNuke() {
        dropsRecords = true
        drafts = []
        editedDraftIDs = []
        conclude(.dataDeleted)
        close()
    }

    func rename(_ id: PlaylistBuilderSessionDraft.ID, to name: String) {
        edit(id) { $0.name = name }
    }

    func removeEpisodes(_ episodeIDs: Set<String>, from id: PlaylistBuilderSessionDraft.ID) {
        edit(id) { draft in
            guard case .manual(let episodes) = draft.content else {
                return
            }
            draft.content = .manual(episodes.filter { !episodeIDs.contains($0.episodeID) })
        }
    }

    func moveEpisodes(in id: PlaylistBuilderSessionDraft.ID, from source: IndexSet, to destination: Int) {
        edit(id) { draft in
            guard case .manual(let episodes) = draft.content,
                  let moved = Self.moving(episodes, from: source, to: destination)
            else {
                return
            }
            draft.content = .manual(moved)
        }
    }

    func setShows(_ podcastIDs: Set<String>, in id: PlaylistBuilderSessionDraft.ID) {
        edit(id) { draft in
            guard case .smart(var rule, _, _) = draft.content else {
                return
            }
            rule.podcastIDs = podcastIDs.sorted()
            rule.priorityPodcastIDs = rule.priorityPodcastIDs?.filter { podcastIDs.contains($0) }
            draft.content = .smart(rule: rule, namedShows: true, matchesNow: matchCount(of: rule, namedShows: true))
        }
    }

    func useEveryShow(in id: PlaylistBuilderSessionDraft.ID) {
        edit(id) { draft in
            guard case .smart(var rule, _, _) = draft.content else {
                return
            }
            rule.podcastIDs = nil
            draft.content = .smart(rule: rule, namedShows: false, matchesNow: matchCount(of: rule, namedShows: false))
        }
    }

    func sortEpisodes(in id: PlaylistBuilderSessionDraft.ID, by order: PlaylistItemSortOrder) {
        edit(id) { draft in
            guard case .manual(let episodes) = draft.content else {
                return
            }
            draft.content = .manual(order.sorted(episodes, date: \.publishedAt))
        }
    }

    /// A saved draft leaves `drafts`; a failed one stays, with `saveErrorMessage` saying why. A smart
    /// draft that lost shows since it was shown saves nothing: it is updated, with no error, and the
    /// next call saves it.
    func save(_ id: PlaylistBuilderSessionDraft.ID, modelContext: ModelContext) -> String? {
        guard activity == .idle, !dropsRecords, let index = drafts.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        let draft = drafts[index]
        let playlists = dependencies.playlists
        _ = playlists.consumeLastErrorMessage()
        let created: PlaylistSummary?
        let kind: PlaylistBuilderSavedKind
        switch draft.content {
        case .manual(let episodes):
            kind = .manual
            created = playlists.create(name: draft.name, episodes: episodes, origin: .ai, modelContext: modelContext)
        case .smart(let rule, let namedShows, _):
            kind = .smart
            guard let savable = savableRule(rule, namedShows: namedShows) else {
                saveErrorMessage = "None of this playlist's shows are in your library."
                return nil
            }
            guard savable == rule.normalized() else {
                drafts[index].content = .smart(
                    rule: savable,
                    namedShows: namedShows,
                    matchesNow: matchCount(of: savable, namedShows: namedShows)
                )
                drafts[index].lostUnfollowedShows = true
                saveErrorMessage = nil
                return nil
            }
            created = playlists.create(
                name: draft.name,
                kind: .smart,
                rule: savable,
                origin: .ai,
                modelContext: modelContext
            )
        }
        guard let created else {
            saveErrorMessage = playlists.consumeLastErrorMessage() ?? "Unable to create the playlist."
            return nil
        }
        saveErrorMessage = nil
        drafts.remove(at: index)
        editedDraftIDs.remove(id)
        savedKind = kind
        conclude(.saved)
        writeSummary()
        return created.playlistID
    }

    private var consentStands: Bool {
        provider.map { dependencies.consent.isGranted($0) } ?? false
    }

    private func publish(provider: AnalysisProvider?, model: AnalysisModelEntry?) {
        self.provider = provider
        modelID = model?.modelID
        modelLabel = model?.label
    }

    private func accept(_ text: String) {
        if !lastRequestLaunched, let last = requests.indices.last {
            requests[last] = PlaylistBuilderSessionRequest(id: last, text: text, firstStepID: steps.count)
        } else {
            requests.append(PlaylistBuilderSessionRequest(id: requests.count, text: text, firstStepID: steps.count))
        }
        lastRequestLaunched = false
    }

    private func conclude(_ reason: EndOfConversation) {
        if endOfConversation == nil || reason == .dataDeleted {
            endOfConversation = reason
        }
        canContinue = false
    }

    private func edit(_ id: PlaylistBuilderSessionDraft.ID, _ change: (inout PlaylistBuilderSessionDraft) -> Void) {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else {
            return
        }
        var draft = drafts[index]
        change(&draft)
        guard draft != drafts[index] else {
            return
        }
        drafts[index] = draft
        editedDraftIDs.insert(id)
    }

    // MARK: The run

    private func open(with request: String, modelContext: ModelContext) {
        guard dependencies.isEnabled else {
            return end(.unavailable)
        }
        dependencies.selection.loadChoice(for: .playlistBuilder, modelContext: modelContext)
        let route: PlaylistBuilderRoute
        switch dependencies.routes.resolvePlaylistBuilder() {
        case .route(let resolved):
            route = resolved
        case .keyRequired(let reason):
            return end(.keyRequired(reason))
        case .unavailable:
            return end(.unavailable)
        }
        guard route.provider == provider, route.model.modelID == modelID else {
            return endForChangedProvider(route, modelContext: modelContext)
        }
        guard dependencies.consent.isGranted(route.provider, modelContext: modelContext) else {
            return end(.consentRequired)
        }
        publish(provider: route.provider, model: route.model)
        guard route.provider == .google else {
            return begin(route, request: request, modelContext: modelContext)
        }
        waitingSince = dependencies.now()
        activity = .checkingKey
        keyCheck = Task {
            guard !stopRequested, !isClosed else {
                keyCheck = nil
                return end(.stopped)
            }
            guard dependencies.consent.isGranted(route.provider) else {
                keyCheck = nil
                return end(.consentRequired)
            }
            let tier = await dependencies.transports.checkTier(key: route.key)
            keyCheck = nil
            guard !stopRequested else {
                return end(.stopped)
            }
            switch tier {
            case .notFreeTier:
                begin(route, request: request, modelContext: modelContext)
            case .freeTier:
                end(.freeTierKey)
            case .inconclusive:
                end(.keyCheckInconclusive)
            }
        }
    }

    private func endForChangedProvider(_ route: PlaylistBuilderRoute, modelContext: ModelContext) {
        publish(provider: route.provider, model: route.model)
        // Loads this provider's consent into memory; the ending does not depend on it.
        _ = dependencies.consent.isGranted(route.provider, modelContext: modelContext)
        end(.providerChanged)
    }

    private func begin(_ route: PlaylistBuilderRoute, request: String, modelContext: ModelContext) {
        guard route.provider == provider else {
            return endForChangedProvider(route, modelContext: modelContext)
        }
        let snapshot = PlaylistBuilderLibrarySnapshot.capture(
            library: dependencies.library,
            playlists: dependencies.playlists
        )
        let date = snapshot.calendar.dateComponents([.year, .month, .day], from: dependencies.now())
        guard let year = date.year, let month = date.month, let day = date.day,
              let today = PlaylistBuilderDay(year: year, month: month, day: day)
        else {
            return end(.unavailable)
        }
        let recorder = PlaylistBuilderRunRecorder(
            runID: runID,
            provider: route.provider,
            modelID: route.model.modelID,
            policyRevision: route.block.revision,
            bundleVersion: route.bundleVersion,
            startedAt: dependencies.now()
        )
        let provider = route.provider
        let transport: any ConversationTransport
        do {
            transport = try dependencies.transports.makeConversationTransport(
                route: route,
                observer: recorder,
                stillAllowed: { [weak self] in await self?.maySend(to: provider) ?? false }
            )
        } catch {
            return end(.unavailable)
        }
        let appLibrary = PlaylistBuilderAppLibrary(
            snapshot: snapshot,
            cache: dependencies.library.localCache,
            preview: { [weak self] rule, limit in
                self?.preview(rule, limit: limit) ?? PlaylistBuilderRulePreview(episodes: [], total: 0)
            }
        )
        let engine = Engine(
            policy: route.policy,
            modelID: route.model.modelID,
            thinking: route.model.thinking,
            today: today,
            transport: transport,
            library: appLibrary
        )
        self.engine = engine
        self.recorder = recorder
        self.appLibrary = appLibrary
        self.today = today
        keyDigest = route.key.digest
        maxSessionInputTokens = route.policy.limits.maxSessionInputTokens
        requestCharacterLimit = route.policy.limits.maxRequestCharacters
        launch(engine, request: request, modelContext: modelContext)
    }

    /// `nil` continues the request in hand.
    private func launch(_ engine: Engine, request: String?, modelContext: ModelContext) {
        // The wait counts from the tap, so a run that follows Google's key check keeps its start.
        if activity == .idle {
            waitingSince = dependencies.now()
        }
        activity = .running
        isContinuation = request == nil
        if !isContinuation {
            requestToolCalls = [:]
            lastRequestLaunched = true
        }
        finalReplyNotes = nil
        Task {
            let events: AsyncStream<Engine.Event>
            if let request {
                events = await engine.run(request)
            } else {
                events = await engine.resume()
            }
            // A stop can land before the run exists:
            //   stop(): engine.cancel() finds nothing running
            //   engine.run(): starts the first send
            if stopRequested {
                await engine.cancel()
            }
            for await event in events {
                handle(event, modelContext: modelContext)
            }
        }
    }

    private func handle(_ event: Engine.Event, modelContext: ModelContext) {
        switch event {
        case .modelText(let text):
            finalReplyNotes?.append(text)
            steps.append(PlaylistBuilderStep(id: steps.count, kind: .note(text), state: .finished(rows: nil, total: nil)))
        case .toolStarted(let call):
            runningStepIndex = nil
            proposalStepIndex = nil
            finalReplyNotes = nil
            guard let tool = PlaylistBuilderTool(rawValue: call.name) else {
                return
            }
            requestToolCalls[tool, default: 0] += 1
            runningStepIndex = steps.count
            steps.append(PlaylistBuilderStep(id: steps.count, kind: .tool(PlaylistBuilderStepCall(tool: tool)), state: .running))
        case .toolFinished(let call, let output, let ran):
            waitingSince = dependencies.now()
            if call.name == PlaylistBuilderTool.proposeSmartPlaylist.rawValue {
                proposedMatches = Self.integer(output["matches_now"])
            }
            if let runningStepIndex, case .tool(let started) = steps[runningStepIndex].kind {
                let state = Self.state(of: output)
                steps[runningStepIndex] = PlaylistBuilderStep(
                    id: runningStepIndex,
                    kind: .tool(Self.filled(started, from: ran, in: appLibrary)),
                    state: state
                )
                if state != .refused, [.proposePlaylist, .proposeSmartPlaylist].contains(started.tool) {
                    proposalStepIndex = runningStepIndex
                }
            }
            runningStepIndex = nil
        case .drafted(let draft, let replaced):
            if let proposalStepIndex, case .tool(var proposal) = steps[proposalStepIndex].kind {
                proposal.draftName = draft.name
                steps[proposalStepIndex].kind = .tool(proposal)
            }
            proposalStepIndex = nil
            adopt(draft, replacing: replaced)
        case .turnFinished:
            finalReplyNotes = []
            recordUsage(modelContext: modelContext)
        case .finished(let result):
            finish(result, modelContext: modelContext)
        }
    }

    /// A draft the app cannot hold leaves the one it replaced too, as the engine dropped that.
    private func adopt(_ draft: Engine.Draft, replacing replaced: String?) {
        guard !dropsRecords else {
            return
        }
        let index = replaced.flatMap { id in drafts.firstIndex { $0.id == id } }
        let lostEdits = replaced.map { editedDraftIDs.remove($0) != nil } ?? false
        let content = Self.content(of: draft.content, in: appLibrary, matchesNow: proposedMatches)
        proposedMatches = nil
        guard let content else {
            if let index {
                drafts.remove(at: index)
            }
            return
        }
        let adopted = PlaylistBuilderSessionDraft(
            id: draft.handle,
            requestID: requests.count - 1,
            name: draft.name,
            note: draft.note,
            content: content,
            lostListenerEdits: lostEdits
        )
        if let index {
            drafts[index] = adopted
        } else {
            drafts.append(adopted)
        }
        requests[adopted.requestID].madeDraft = true
    }

    private func finish(_ result: Engine.Result, modelContext: ModelContext) {
        recordUsage(modelContext: modelContext)
        let outcome = PlaylistBuilderRequestOutcome(
            outcome: result.outcome,
            limit: result.limit,
            sends: result.progress.sends,
            toolCalls: requestToolCalls,
            draftsStanding: result.drafts.count
        )
        if isContinuation, !outcomes.isEmpty {
            outcomes[outcomes.count - 1] = outcome
        } else {
            outcomes.append(outcome)
        }
        let summary = recorder?.summary(requests: outcomes, saved: savedKind, endedAt: dependencies.now())
        if let summary, !dropsRecords {
            dependencies.writeSummary(summary)
        }
        // Free tier is read from the send records, not the outcome: a stop landing at the same
        // moment reports the run as stopped.
        let ending: Ending = summary?.freeTier == true ? .freeTierKey : endingAfter(result)
        let resumable = if case .failed(let failure) = ending { failure.allowsResume } else { false }
        canContinue = resumable && endOfConversation == nil
        if let last = requests.indices.last {
            requests[last].limit = result.limit
            requests[last].durationIssue = requests[last].madeDraft ? nil : result.durationIssue
            if requests[last].durationIssue == nil, ending == .proposed || ending == .noProposal, let notes = finalReplyNotes, !notes.isEmpty {
                requests[last].closingText = notes.joined(separator: "\n")
            }
        }
        let spent = result.limit == .tokens
            || (maxSessionInputTokens.map { result.progress.usage.input >= UInt64($0) } ?? false)
        end(ending, budgetSpent: spent)
    }

    private func endingAfter(_ result: Engine.Result) -> Ending {
        switch result.outcome {
        case .proposed:
            return .proposed
        case .noProposal:
            return .noProposal
        case .stopped:
            return .stopped
        case .capReached:
            return result.limit.map(Ending.limitReached) ?? .noProposal
        case .failed(.freeTier):
            return .freeTierKey
        case .failed(let failure):
            // A stop, a close or withdrawn consent refuses the send unsent, which the engine
            // reports as a key failure.
            if stopRequested {
                return .stopped
            }
            return failure == .keyRequired && !consentStands ? .consentRequired : .failed(failure)
        }
    }

    /// Read by the transport immediately before each send leaves for the provider.
    private func maySend(to provider: AnalysisProvider) -> Bool {
        !stopRequested && !isClosed && dependencies.consent.isGranted(provider)
    }

    private func recordUsage(modelContext: ModelContext) {
        guard let recorder, !dropsRecords else {
            return
        }
        let billed = recorder.billedTokens
        let recorded = dependencies.usage.record(
            provider: recorder.provider,
            feature: .playlistBuilder,
            inputTokens: billed.input,
            outputTokens: billed.output,
            at: dependencies.now(),
            runID: recorder.runID.uuidString,
            modelContext: modelContext
        )
        usageRetryContext = recorded ? nil : modelContext
    }

    private func writeSummary() {
        guard let recorder, !dropsRecords else {
            return
        }
        dependencies.writeSummary(recorder.summary(requests: outcomes, saved: savedKind, endedAt: dependencies.now()))
    }

    private func end(_ ending: Ending, budgetSpent: Bool = false) {
        self.ending = ending
        if let last = requests.indices.last {
            requests[last].ending = ending
        }
        // A key on Google's free tier ends the session for good.
        if ending == .freeTierKey {
            isClosed = true
        }
        if ending == .failed(.keyRequired), let provider, let keyDigest {
            keyChange = dependencies.transports.keyChange(provider: provider, keyDigest: keyDigest)
        }
        if let reason = conversationEnd(after: ending, budgetSpent: budgetSpent) {
            conclude(reason)
        }
        waitingSince = nil
        activity = .idle
    }

    private func conversationEnd(after ending: Ending, budgetSpent: Bool) -> EndOfConversation? {
        switch ending {
        case .freeTierKey:
            return .freeTierKey
        case .failed(.keyRequired):
            return .keyChanged
        case .failed(.invalidKey):
            return .keyRejected
        case .failed(.missingSignature), .failed(.modelUnavailable):
            return .unsendable
        default:
            break
        }
        return budgetSpent ? .budgetSpent : nil
    }
}
