import Foundation
import Observation
import SwiftData

@Observable
final class LibraryDisplaySettingsStore {
    static let layoutPreferenceKey = "library.layout"
    static let sortOrderPreferenceKey = "library.sortOrder"
    static let showsNewEpisodeBadgesPreferenceKey = "library.showsNewEpisodeBadges"
    private static let manualOrderPreferenceKey = "library.manualOrder"

    private(set) var layout = LibraryLayoutPreference.automatic
    private(set) var sortOrder = LibrarySortOrder.title
    private(set) var showsNewEpisodeBadges = true
    private(set) var lastErrorMessage: String?
    private var manualOrder: [String] = []

    @ObservationIgnored private var pendingManualOrder: [String]?
    @ObservationIgnored private let save: (ModelContext) throws -> Void

    init(save: @escaping (ModelContext) throws -> Void = { try $0.save() }) {
        self.save = save
    }

    func load(modelContext: ModelContext) {
        let context = ModelContext(modelContext.container)
        do {
            layout = try storedValue(forKey: Self.layoutPreferenceKey, context: context)
                .flatMap(LibraryLayoutPreference.init(rawValue:)) ?? .automatic
            sortOrder = try storedValue(forKey: Self.sortOrderPreferenceKey, context: context)
                .flatMap(LibrarySortOrder.init(rawValue:)) ?? .title
            manualOrder = try readManualOrder(in: context)
            showsNewEpisodeBadges = try storedValue(forKey: Self.showsNewEpisodeBadgesPreferenceKey, context: context)
                .flatMap(Bool.init) ?? true
            lastErrorMessage = nil
        } catch {
            layout = .automatic
            sortOrder = .title
            manualOrder = []
            showsNewEpisodeBadges = true
            lastErrorMessage = "Unable to load Library settings: \(error.localizedDescription)"
        }
    }

    func orderedSubscriptions(in library: LibraryStore) -> [SubscriptionRecord] {
        sortOrder.sorted(
            library.subscriptions,
            manualOrder: manualOrder,
            latestReleaseDate: library.latestReleasedEpisodeDate(forPodcastID:)
        )
    }

    func subscriptionsForManualOrdering(in library: LibraryStore) -> [SubscriptionRecord] {
        let initial = manualOrder.isEmpty ? orderedSubscriptions(in: library) : library.subscriptions
        return LibrarySortOrder.manuallyOrdered(initial, by: manualOrder)
    }

    @discardableResult
    func setManualOrder(_ podcastIDs: [String], modelContext: ModelContext) -> Bool {
        var order: [String] = []
        let succeeded = persist(
            modelContext: modelContext,
            failureDescription: "Unable to save Library order"
        ) { context in
            let active = try context.fetch(FetchDescriptor<SubscriptionRecord>(
                predicate: #Predicate { !$0.isArchived },
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.feedURL)]
            ))
            order = LibrarySortOrder.manuallyOrdered(active, by: podcastIDs).map(\.feedURL)
            try writeManualOrder(order, in: context)
            try LocalPreferenceRecord.upsert(
                key: Self.sortOrderPreferenceKey,
                value: LibrarySortOrder.manual.rawValue,
                modelContext: context
            )
        }
        guard succeeded else { return false }
        manualOrder = order
        sortOrder = .manual
        return true
    }

    /// Automatic is the absence of a choice, so selecting it deletes every
    /// row for the key; an older duplicate can't resurface as the winner.
    @discardableResult
    func setLayout(_ layout: LibraryLayoutPreference, modelContext: ModelContext) -> Bool {
        guard self.layout != layout else {
            return true
        }
        guard persist(
            layout == .automatic ? nil : layout.rawValue,
            forKey: Self.layoutPreferenceKey,
            modelContext: modelContext,
            failureDescription: "Unable to update Library layout"
        ) else {
            return false
        }

        self.layout = layout
        return true
    }

    @discardableResult
    func setSortOrder(_ sortOrder: LibrarySortOrder, modelContext: ModelContext) -> Bool {
        guard self.sortOrder != sortOrder else {
            return true
        }
        guard persist(
            sortOrder.rawValue,
            forKey: Self.sortOrderPreferenceKey,
            modelContext: modelContext,
            failureDescription: "Unable to update Library sort order"
        ) else {
            return false
        }

        self.sortOrder = sortOrder
        return true
    }

    @discardableResult
    func setShowsNewEpisodeBadges(_ showsNewEpisodeBadges: Bool, modelContext: ModelContext) -> Bool {
        guard self.showsNewEpisodeBadges != showsNewEpisodeBadges else {
            return true
        }
        guard persist(
            String(showsNewEpisodeBadges),
            forKey: Self.showsNewEpisodeBadgesPreferenceKey,
            modelContext: modelContext,
            failureDescription: "Unable to update new episode badges"
        ) else {
            return false
        }

        self.showsNewEpisodeBadges = showsNewEpisodeBadges
        return true
    }

    func clearLastError() {
        lastErrorMessage = nil
    }

    private func persist(
        _ value: String?,
        forKey key: String,
        modelContext: ModelContext,
        failureDescription: String
    ) -> Bool {
        persist(modelContext: modelContext, failureDescription: failureDescription) { context in
            if let value {
                try LocalPreferenceRecord.upsert(key: key, value: value, modelContext: context)
            } else {
                try LocalPreferenceRecord.deletePreferences(forKey: key, modelContext: context)
            }
        }
    }

    private func persist(
        modelContext: ModelContext,
        failureDescription: String,
        changes: (ModelContext) throws -> Void
    ) -> Bool {
        let context = ModelContext(modelContext.container)
        context.autosaveEnabled = false
        do {
            try changes(context)
            try save(context)
            lastErrorMessage = nil
            return true
        } catch {
            lastErrorMessage = "\(failureDescription): \(error.localizedDescription)"
            return false
        }
    }

    private func storedValue(forKey key: String, context: ModelContext) throws -> String? {
        try LocalPreferenceRecord.preference(forKey: key, modelContext: context)?.value
    }

    private func readManualOrder(in context: ModelContext) throws -> [String] {
        try storedValue(forKey: Self.manualOrderPreferenceKey, context: context)
            .flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
    }

    private func writeManualOrder(_ order: [String], in context: ModelContext) throws {
        let value = String(decoding: try JSONEncoder().encode(order), as: UTF8.self)
        try LocalPreferenceRecord.upsert(key: Self.manualOrderPreferenceKey, value: value, modelContext: context)
    }
}

extension LibraryDisplaySettingsStore: EpisodeIdentitySidecarMigrating {
    func migrateEpisodeSidecars(
        from oldEpisodeID: String, to newEpisodeID: String,
        canonicalPodcastID: String, modelContext: ModelContext
    ) throws {}

    func migrateFeedSidecars(from old: String, to new: String, modelContext: ModelContext) throws {
        var order = try readManualOrder(in: ModelContext(modelContext.container))
        guard let index = order.firstIndex(of: old) else { return }
        if order.contains(new) {
            order.remove(at: index)
        } else {
            order[index] = new
        }
        try writeManualOrder(order, in: modelContext)
        pendingManualOrder = order
    }

    func finishEpisodeSidecarMigration(committed: Bool) {
        if committed, let pendingManualOrder {
            manualOrder = pendingManualOrder
        }
        pendingManualOrder = nil
    }
}
