import Foundation

enum NoticeGate {
    private static let day: TimeInterval = 24 * 60 * 60
    private static let maximumShowings = 2
    private static let secondShowingGap: TimeInterval = 7 * day
    private static let retiringEndings: Set<NoticeEnding> = [.dismissed, .acted]

    static func isQuiet(_ facts: NoticeQuietFacts, now: Date) -> Bool {
        guard let onboardingCompletedAt = facts.onboardingCompletedAt else {
            return false
        }
        return !facts.isNowPlayingPresented
            && !facts.isParakeetToastPresented
            && !facts.hasKeyRequiredRequest
            && facts.isLibraryIdle
            && hasPassed(day, since: onboardingCompletedAt, now: now)
    }

    static func allowsNoticeToday(outcomes: [NoticeOutcome], now: Date) -> Bool {
        outcomes.compactMap(\.lastShownAt).allSatisfy { hasPassed(day, since: $0, now: now) }
    }

    static func isEligible(_ outcome: NoticeOutcome?, now: Date) -> Bool {
        guard let outcome else {
            return true
        }
        if let ending = outcome.ending, retiringEndings.contains(ending) {
            return false
        }
        guard outcome.showings < maximumShowings else {
            return false
        }
        return outcome.lastShownAt.map { hasPassed(secondShowingGap, since: $0, now: now) } ?? true
    }

    private static func hasPassed(_ interval: TimeInterval, since date: Date, now: Date) -> Bool {
        now.timeIntervalSinceReferenceDate - date.timeIntervalSinceReferenceDate >= interval
    }
}
