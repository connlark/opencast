import Foundation
import Observation
import SwiftData

@Observable
final class NoticeCenter {
    private static let showsTipsPreferenceKey = "notices.showTips"
    private static let retiredRuleIDsPreferenceKey = "notices.retiredRuleIDs"
    private static let quietPeriodAfterOnboarding: TimeInterval = 24 * 60 * 60

    private(set) var showsTips = true
    private(set) var current: Notice?
    private(set) var lastErrorMessage: String?

    @ObservationIgnored private let rules: [any NoticeRule]
    @ObservationIgnored private let mode: NoticeMode
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var retiredRuleIDs: Set<String> = []

    init(
        rules: [any NoticeRule] = [AccurateModelNoticeRule()],
        mode: NoticeMode = .live,
        now: @escaping () -> Date = { .now }
    ) {
        self.rules = rules
        self.mode = mode
        self.now = now
    }

    func load(modelContext: ModelContext) {
        let context = ModelContext(modelContext.container)
        do {
            let value = try LocalPreferenceRecord.preference(forKey: Self.showsTipsPreferenceKey, modelContext: context)?.value
            showsTips = value == nil || value == "true"
        } catch {
            // The listener may have turned tips off.
            showsTips = false
        }
        let retired = try? LocalPreferenceRecord.preference(forKey: Self.retiredRuleIDsPreferenceKey, modelContext: context)?.value
        retiredRuleIDs = retired.flatMap { try? JSONDecoder().decode(Set<String>.self, from: Data($0.utf8)) } ?? []
        isLoaded = true
    }

    func setShowsTips(_ showsTips: Bool, modelContext: ModelContext) {
        guard isLoaded else {
            return
        }
        do {
            try persist(String(showsTips), forKey: Self.showsTipsPreferenceKey, modelContext: modelContext)
        } catch {
            lastErrorMessage = "Unable to update Show Tips: \(error.localizedDescription)"
            return
        }

        lastErrorMessage = nil
        self.showsTips = showsTips
        if !showsTips {
            current = nil
        }
    }

    func evaluate(
        onboardingCompletedAt: () -> Date?,
        isQuiet: () -> Bool,
        signals: () -> NoticeSignals
    ) async {
        switch mode {
        case .suppressed:
            return
        case .forced(let notice):
            if canPresent(ruleID: notice.id) {
                current = notice
            }
        case .live:
            func isGateOpen(for rule: any NoticeRule) -> Bool {
                canPresent(ruleID: rule.id) && isQuiet() && isPastFirstDay(onboardingCompletedAt: onboardingCompletedAt())
            }
            for rule in rules where isGateOpen(for: rule) {
                // The rule suspends, so the gate is checked again before publishing.
                if let notice = await rule.notice(from: signals()), !Task.isCancelled, isGateOpen(for: rule) {
                    current = notice
                }
            }
        }
    }

    func retire(ruleID: String, modelContext: ModelContext) {
        guard isLoaded, current?.id == ruleID else {
            return
        }
        current = nil
        retiredRuleIDs.insert(ruleID)
        do {
            let ids = String(decoding: try JSONEncoder().encode(retiredRuleIDs), as: UTF8.self)
            try persist(ids, forKey: Self.retiredRuleIDsPreferenceKey, modelContext: modelContext)
        } catch {
            // A failed persist only means the tip can show again on a later launch.
        }
    }

    func resetForDataNuke() {
        current = nil
        isLoaded = false
    }

    private func canPresent(ruleID: String) -> Bool {
        isLoaded && showsTips && current == nil && !retiredRuleIDs.contains(ruleID)
    }

    private func isPastFirstDay(onboardingCompletedAt: Date?) -> Bool {
        guard let onboardingCompletedAt else {
            return false
        }
        let elapsed = now().timeIntervalSinceReferenceDate - onboardingCompletedAt.timeIntervalSinceReferenceDate
        return elapsed >= Self.quietPeriodAfterOnboarding
    }

    private func persist(_ value: String, forKey key: String, modelContext: ModelContext) throws {
        let context = ModelContext(modelContext.container)
        context.autosaveEnabled = false
        try LocalPreferenceRecord.upsert(key: key, value: value, modelContext: context)
        try context.save()
    }
}
