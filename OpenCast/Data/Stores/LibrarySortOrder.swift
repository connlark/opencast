import Foundation

enum LibrarySortOrder: String, CaseIterable, Identifiable, Sendable {
    case title
    case recentEpisodes
    case manual

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .title:
            "Title"
        case .recentEpisodes:
            "Recent Episodes"
        case .manual:
            "Manual"
        }
    }

    func sorted(
        _ subscriptions: [SubscriptionRecord],
        manualOrder: [String] = [],
        latestReleaseDate: (String) -> Date?
    ) -> [SubscriptionRecord] {
        switch self {
        case .title:
            return subscriptions
        case .manual:
            return Self.manuallyOrdered(subscriptions, by: manualOrder)
        case .recentEpisodes:
            let dated = subscriptions.map { (subscription: $0, releasedAt: latestReleaseDate($0.feedURL)) }
            return dated
                .sorted { lhs, rhs in
                    switch (lhs.releasedAt, rhs.releasedAt) {
                    case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
                        return lhsDate > rhsDate
                    case (.some, nil):
                        return true
                    case (nil, .some):
                        return false
                    default:
                        let titleOrder = lhs.subscription.title.localizedStandardCompare(rhs.subscription.title)
                        guard titleOrder == .orderedSame else {
                            return titleOrder == .orderedAscending
                        }
                        return lhs.subscription.feedURL < rhs.subscription.feedURL
                    }
                }
                .map(\.subscription)
        }
    }

    static func manuallyOrdered(_ subscriptions: [SubscriptionRecord], by podcastIDs: [String]) -> [SubscriptionRecord] {
        let saved = Set(podcastIDs)
        var shows: [String: SubscriptionRecord] = [:]
        var additions: [SubscriptionRecord] = []
        for subscription in subscriptions {
            let id = subscription.feedURL
            guard shows[id] == nil else { continue }
            shows[id] = subscription
            if !saved.contains(id) {
                additions.append(subscription)
            }
        }
        return podcastIDs.compactMap { shows.removeValue(forKey: $0) } + additions
    }
}
