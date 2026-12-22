import Foundation
import Observation
import SwiftData

@Observable
final class NoticeCenter {
    private static let keptPeriod: TimeInterval = 30 * 24 * 60 * 60

    private(set) var showsTips = true
    private(set) var current: Notice?
    private(set) var lastErrorMessage: String?
    /// Nil until the first read, and the truth from then on.
    private var outcomes: [NoticeOutcome]?

    @ObservationIgnored private let rules: [any NoticeRule]
    @ObservationIgnored private let mode: NoticeMode
    @ObservationIgnored private let store: NoticeOutcomeStore
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (Duration) async throws -> Void

    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var hasStorageFailure = false
    @ObservationIgnored private var hasUnsavedOutcomes = false
    @ObservationIgnored private var hasPresentedForcedNotice = false
    @ObservationIgnored private var isEvaluating = false
    @ObservationIgnored private var evaluationToken = 0

    @ObservationIgnored private(set) var isShowingCounted = false
    @ObservationIgnored private var onScreenScenes: Set<UUID> = []
    @ObservationIgnored private var heldScenes: Set<UUID> = []
    @ObservationIgnored private var timeLeft: Duration?
    @ObservationIgnored private var clock: (task: Task<Void, Never>, startedAt: Date)?
    @ObservationIgnored private var clockContext: ModelContext?

    init(
        rules: [any NoticeRule] = NoticeRegistry.rules,
        mode: NoticeMode = .live,
        store: NoticeOutcomeStore = NoticeOutcomeStore(),
        now: @escaping () -> Date = { .now },
        sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.rules = rules
        self.mode = mode
        self.store = store
        self.now = now
        self.sleep = sleep
    }

    var kept: [NoticeOutcome] {
        let cutoff = now().timeIntervalSinceReferenceDate - Self.keptPeriod
        return (outcomes ?? [])
            .compactMap { outcome in
                outcome.endedAt.map { (outcome: outcome, endedSeconds: $0.timeIntervalSinceReferenceDate) }
            }
            .filter { $0.endedSeconds >= cutoff }
            .sorted { $0.endedSeconds > $1.endedSeconds }
            .map(\.outcome)
    }

    func load(modelContext: ModelContext) {
        do {
            showsTips = try store.showsTips(modelContext: modelContext)
        } catch {
            hasStorageFailure = true
        }
        isLoaded = true
    }

    @discardableResult
    func setShowsTips(_ showsTips: Bool, modelContext: ModelContext) -> Bool {
        guard isLoaded else {
            return false
        }
        guard self.showsTips != showsTips else {
            return true
        }
        do {
            try store.saveShowsTips(showsTips, modelContext: modelContext)
        } catch {
            evaluationToken += 1
            hasStorageFailure = true
            lastErrorMessage = "Unable to update Show Tips: \(error.localizedDescription)"
            return false
        }

        lastErrorMessage = nil
        self.showsTips = showsTips
        evaluationToken += 1
        if !showsTips {
            // A notice nobody saw is withdrawn without an outcome, so its rule is not retired.
            if isShowingCounted {
                end(.dismissed, modelContext: modelContext)
            } else {
                clearCurrent()
            }
        }
        return true
    }

    func evaluate(
        quiet: () -> NoticeQuietFacts,
        signals: () -> NoticeSignals,
        modelContext: ModelContext
    ) async {
        guard !isEvaluating else {
            return
        }
        isEvaluating = true
        defer {
            isEvaluating = false
        }

        if case .forced(let notice, _) = mode {
            presentForcedNotice(notice, modelContext: modelContext)
            return
        }

        let eligibleRules = eligibleRules(quiet: quiet, modelContext: modelContext)
        guard !eligibleRules.isEmpty else {
            return
        }
        let token = evaluationToken
        let signals = signals()
        for rule in eligibleRules {
            let notice = await rule.notice(from: signals)
            guard !Task.isCancelled, token == evaluationToken else {
                return
            }
            guard let notice else {
                continue
            }
            // The gate again, on fresh values: the rule suspended, and nothing may suspend from here on.
            if self.eligibleRules(quiet: quiet, modelContext: modelContext).contains(where: { $0.id == rule.id }) {
                present(notice)
            }
            return
        }
    }

    func update(scene: UUID, isOnScreen: Bool, isHeld: Bool, modelContext: ModelContext) {
        guard let current else {
            return
        }
        let wasOnScreen = !onScreenScenes.isEmpty
        if isOnScreen {
            onScreenScenes.insert(scene)
        } else {
            onScreenScenes.remove(scene)
        }
        if isHeld {
            heldScenes.insert(scene)
        } else {
            heldScenes.remove(scene)
        }
        if isOnScreen, !wasOnScreen {
            recordOnScreen(current, modelContext: modelContext)
        }
        clockContext = modelContext
        updateClock()
    }

    func removeScene(_ scene: UUID) {
        onScreenScenes.remove(scene)
        heldScenes.remove(scene)
        updateClock()
    }

    func dismiss(modelContext: ModelContext) {
        evaluationToken += 1
        end(.dismissed, modelContext: modelContext)
    }

    func act(ruleID: String, modelContext: ModelContext) -> NoticeAction? {
        evaluationToken += 1
        if let current, current.id == ruleID {
            end(.acted, modelContext: modelContext)
            return current.action
        }
        guard loadOutcomes(modelContext: modelContext),
              var outcome = outcome(for: ruleID),
              let action = rules.first(where: { $0.id == ruleID })?.action
        else {
            return nil
        }
        outcome.ending = .acted
        outcome.endedAt = now()
        record(outcome, modelContext: modelContext)
        return action
    }

    func loadKept(modelContext: ModelContext) {
        loadOutcomes(modelContext: modelContext)
    }

    func resetForDataNuke() {
        evaluationToken += 1
        clearCurrent()
        outcomes = nil
        hasUnsavedOutcomes = false
        isLoaded = false
    }

    private func eligibleRules(quiet: () -> NoticeQuietFacts, modelContext: ModelContext) -> [any NoticeRule] {
        guard mayPresent(modelContext: modelContext),
              NoticeGate.isQuiet(quiet(), now: now()),
              loadOutcomes(modelContext: modelContext),
              NoticeGate.allowsNoticeToday(outcomes: outcomes ?? [], now: now())
        else {
            return []
        }
        return rules.filter { NoticeGate.isEligible(outcome(for: $0.id), now: now()) }
    }

    private func mayPresent(modelContext: ModelContext) -> Bool {
        guard showsTips, isLoaded, current == nil, !hasStorageFailure else {
            return false
        }
        if case .suppressed = mode {
            return false
        }
        return saveOutcomesIfNeeded(modelContext: modelContext)
    }

    private func presentForcedNotice(_ notice: Notice, modelContext: ModelContext) {
        guard !hasPresentedForcedNotice,
              mayPresent(modelContext: modelContext),
              loadOutcomes(modelContext: modelContext)
        else {
            return
        }
        hasPresentedForcedNotice = true
        present(notice)
    }

    private func present(_ notice: Notice) {
        if case .forced(_, runsClock: false) = mode {
            timeLeft = nil
        } else {
            timeLeft = notice.kind.lifetime
        }
        current = notice
    }

    private func recordOnScreen(_ notice: Notice, modelContext: ModelContext) {
        var outcome = NoticeOutcome(
            notice: notice,
            showings: outcome(for: notice.id)?.showings ?? 0,
            lastShownAt: now()
        )
        if !isShowingCounted {
            isShowingCounted = true
            outcome.showings += 1
        }
        record(outcome, modelContext: modelContext)
    }

    private func end(_ ending: NoticeEnding, modelContext: ModelContext) {
        guard let current else {
            return
        }
        let endedAt = now()
        var outcome = outcome(for: current.id) ?? NoticeOutcome(notice: current, showings: 0, lastShownAt: nil)
        // A held notice can stay up for hours: it was last shown now, not when it came on screen.
        if !onScreenScenes.isEmpty {
            outcome.lastShownAt = endedAt
        }
        outcome.ending = ending
        outcome.endedAt = endedAt
        clearCurrent()
        record(outcome, modelContext: modelContext)
    }

    private func clearCurrent() {
        clock?.task.cancel()
        clock = nil
        clockContext = nil
        timeLeft = nil
        onScreenScenes = []
        heldScenes = []
        isShowingCounted = false
        current = nil
    }

    private func updateClock() {
        if !onScreenScenes.isEmpty, heldScenes.isEmpty {
            startClock()
        } else {
            pauseClock()
        }
    }

    private func startClock() {
        guard clock == nil, let timeLeft, let clockContext else {
            return
        }
        let task = Task { [weak self, sleep] in
            do {
                try await sleep(timeLeft)
            } catch {
                return
            }
            // A pause can land after the sleep returned and before this ran.
            guard !Task.isCancelled else {
                return
            }
            self?.end(.timedOut, modelContext: clockContext)
        }
        clock = (task, now())
    }

    private func pauseClock() {
        guard let clock, let timeLeft else {
            return
        }
        clock.task.cancel()
        self.clock = nil
        let elapsed = now().timeIntervalSinceReferenceDate - clock.startedAt.timeIntervalSinceReferenceDate
        self.timeLeft = max(.zero, timeLeft - .seconds(max(0, elapsed)))
    }

    private func outcome(for ruleID: String) -> NoticeOutcome? {
        outcomes?.first { $0.id == ruleID }
    }

    private func record(_ outcome: NoticeOutcome, modelContext: ModelContext) {
        outcomes = (outcomes ?? []).filter { $0.id != outcome.id } + [outcome]
        hasUnsavedOutcomes = true
        saveOutcomesIfNeeded(modelContext: modelContext)
    }

    @discardableResult
    private func saveOutcomesIfNeeded(modelContext: ModelContext) -> Bool {
        guard hasUnsavedOutcomes, let outcomes else {
            return true
        }
        do {
            try store.saveOutcomes(outcomes, modelContext: modelContext)
            hasUnsavedOutcomes = false
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func loadOutcomes(modelContext: ModelContext) -> Bool {
        guard isLoaded, outcomes == nil else {
            return outcomes != nil
        }
        do {
            outcomes = try store.outcomes(modelContext: modelContext).map { stored in
                var outcome = stored
                // The process ended during this showing.
                if outcome.ending == nil {
                    outcome.ending = .timedOut
                    outcome.endedAt = outcome.lastShownAt
                }
                return outcome
            }
            return true
        } catch {
            hasStorageFailure = true
            return false
        }
    }
}
