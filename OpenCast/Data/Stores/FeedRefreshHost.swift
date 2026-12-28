import Foundation
import SwiftData

protocol FeedRefreshHost: AnyObject {
    var isRefreshingLibrary: Bool { get }
    var isRebuildingLibrary: Bool { get }
    var subscriptions: [SubscriptionRecord] { get }
    var latestRefreshLogByFeedURL: [String: RefreshLogSnapshot] { get }
    var feedURLStringsNeedingLocalCache: [String] { get }
    var automaticRetryAfterByFeedURL: [String: Date] { get }
    func beginRefresh(setsRefreshingState: Bool)
    func endRefresh(setsRefreshingState: Bool, error: (any Error)?)
    func activeSubscription(feedURL: String, modelContext: ModelContext) throws -> SubscriptionRecord?
    func activeSubscriptionFeedURLStrings(modelContext: ModelContext) throws -> [String]
    func reloadFromStore(modelContext: ModelContext) async throws
    func reloadRefreshLogsFromStore() async throws
}
