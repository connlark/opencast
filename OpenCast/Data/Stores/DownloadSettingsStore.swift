import Foundation
import Observation
import SwiftData

@Observable
final class DownloadSettingsStore {
    static let autoDownloadKeyPrefix = "downloads.autoDownloadNewEpisodes."
    static let autoDownloadWatermarkKeyPrefix = "downloads.autoDownloadWatermark."
    static let keepLimitKeyPrefix = "downloads.keepLimit."
    static let detectAdsInNewEpisodesKeyPrefix = "downloads.detectAdsInNewEpisodes."
    static let detectAdsAfterKeyPrefix = "downloads.detectAdsAfter."
    static let defaultAutoDownloadSinceKey = "downloads.defaultAutoDownloadSince"
    static let defaultDetectAdsSinceKey = "downloads.defaultDetectAdsSince"
    static let detectAdsPendingKeyPrefix = "downloads.detectAdsPending."
    static let pauseShorteningDownloadKeyPrefix = "downloads.pauseShorteningDownload."
    static let defaultKeepLimitPreferenceKey = "downloads.defaultKeepLimit"
    static let autoDownloadsWiFiOnlyPreferenceKey = "downloads.autoDownloadsWiFiOnly"
    static let listGroupingPreferenceKey = "downloads.listGrouping"
    private static let keyNamespace = "downloads."

    private(set) var defaultAutoDownloadSince: Date?
    private var defaultDetectAdsSince: Date?
    private var automationOverrides: [String: NewEpisodeDownloadOverrides] = [:]
    private(set) var defaultKeepLimit = DownloadKeepLimit.noLimit
    private(set) var autoDownloadsRequireWiFi = true
    private(set) var listGrouping = DownloadsListGrouping.flat
    private(set) var lastErrorMessage: String?
    private var keepLimitOverridesByPodcastID: [String: DownloadKeepLimit] = [:]
    @ObservationIgnored private var watermarksByPodcastID: [String: Date] = [:]
    @ObservationIgnored private var pendingFeedMigration: ModelContext?
    @ObservationIgnored private(set) var detectAdsPendingPodcastIDsByEpisodeID: [String: String] = [:]
    @ObservationIgnored private(set) var pauseShorteningDownloadMarks: [String: PauseShorteningDownloadMark] = [:]

    @ObservationIgnored private let save: (ModelContext) throws -> Void

    init(save: @escaping (ModelContext) throws -> Void = { try $0.save() }) {
        self.save = save
    }

    func load(modelContext: ModelContext) {
        let context = ModelContext(modelContext.container)
        let namespace = Self.keyNamespace
        do {
            let records = try context.fetch(
                FetchDescriptor<LocalPreferenceRecord>(
                    predicate: #Predicate { $0.key.starts(with: namespace) },
                    sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
                )
            )
            var valuesByKey: [String: String] = [:]
            for record in records where valuesByKey[record.key] == nil {
                valuesByKey[record.key] = record.value
            }

            var loadedAutomation: [String: NewEpisodeDownloadOverrides] = [:]
            var loadedWatermarks: [String: Date] = [:]
            var loadedOverrides: [String: DownloadKeepLimit] = [:]
            var loadedPendingPodcastIDs: [String: String] = [:]
            var loadedPauseShorteningMarks: [String: PauseShorteningDownloadMark] = [:]
            for (key, value) in valuesByKey {
                if let podcastID = Self.identifier(in: key, prefix: Self.autoDownloadKeyPrefix)
                    ?? Self.identifier(in: key, prefix: Self.detectAdsInNewEpisodesKeyPrefix)
                    ?? Self.identifier(in: key, prefix: Self.detectAdsAfterKeyPrefix) {
                    if loadedAutomation[podcastID] == nil {
                        loadedAutomation[podcastID] = Self.overrides(for: podcastID, in: valuesByKey)
                    }
                } else if let podcastID = Self.identifier(in: key, prefix: Self.autoDownloadWatermarkKeyPrefix) {
                    loadedWatermarks[podcastID] = Self.decodeWatermark(value)
                } else if let podcastID = Self.identifier(in: key, prefix: Self.keepLimitKeyPrefix) {
                    loadedOverrides[podcastID] = DownloadKeepLimit(rawValue: value)
                } else if let episodeID = Self.identifier(in: key, prefix: Self.detectAdsPendingKeyPrefix),
                          !value.isEmpty {
                    loadedPendingPodcastIDs[episodeID] = value
                } else if let episodeID = Self.identifier(in: key, prefix: Self.pauseShorteningDownloadKeyPrefix) {
                    loadedPauseShorteningMarks[episodeID] = PauseShorteningDownloadMark(rawValue: value)
                }
            }

            automationOverrides = loadedAutomation
            watermarksByPodcastID = loadedWatermarks
            keepLimitOverridesByPodcastID = loadedOverrides
            detectAdsPendingPodcastIDsByEpisodeID = loadedPendingPodcastIDs
            pauseShorteningDownloadMarks = loadedPauseShorteningMarks
            defaultKeepLimit = valuesByKey[Self.defaultKeepLimitPreferenceKey]
                .flatMap(DownloadKeepLimit.init(rawValue:)) ?? .noLimit
            defaultAutoDownloadSince = defaultKeepLimit == .noLimit ? nil
                : valuesByKey[Self.defaultAutoDownloadSinceKey].flatMap(Self.decodeWatermark)
            defaultDetectAdsSince = defaultAutoDownloadSince == nil ? nil
                : valuesByKey[Self.defaultDetectAdsSinceKey].flatMap(Self.decodeWatermark)
            autoDownloadsRequireWiFi = valuesByKey[Self.autoDownloadsWiFiOnlyPreferenceKey]
                .flatMap(Bool.init) ?? true
            listGrouping = valuesByKey[Self.listGroupingPreferenceKey]
                .flatMap(DownloadsListGrouping.init(rawValue:)) ?? .flat
            lastErrorMessage = nil
        } catch {
            automationOverrides = [:]
            defaultAutoDownloadSince = nil
            defaultDetectAdsSince = nil
            watermarksByPodcastID = [:]
            keepLimitOverridesByPodcastID = [:]
            detectAdsPendingPodcastIDsByEpisodeID = [:]
            pauseShorteningDownloadMarks = [:]
            defaultKeepLimit = .noLimit
            autoDownloadsRequireWiFi = true
            listGrouping = .flat
            lastErrorMessage = "Unable to load download settings: \(error.localizedDescription)"
        }
    }

    var defaultAutoDownloadsNewEpisodes: Bool { defaultAutoDownloadSince != nil }
    var defaultDetectsAdsInNewEpisodes: Bool { defaultDetectAdsSince != nil }

    func autoDownloadOverride(forPodcastID podcastID: String) -> Bool? {
        automationOverrides[podcastID]?.downloads
    }

    func detectAdsOverride(forPodcastID podcastID: String) -> Bool? {
        automationOverrides[podcastID]?.detectsAds
    }

    func autoDownloadsNewEpisodes(forPodcastID podcastID: String) -> Bool {
        autoDownloadOverride(forPodcastID: podcastID) ?? defaultAutoDownloadsNewEpisodes
    }

    func autoDownloadPodcastIDs(in active: Set<String>) -> [String] {
        if defaultAutoDownloadsNewEpisodes {
            return active.filter { autoDownloadsNewEpisodes(forPodcastID: $0) }.sorted()
        }
        return automationOverrides.compactMap { id, choice in
            choice.downloads == true && active.contains(id) ? id : nil
        }.sorted()
    }

    func autoDownloadWatermark(forPodcastID podcastID: String) -> Date? {
        watermarksByPodcastID[podcastID]
    }

    func keepLimitOverride(forPodcastID podcastID: String) -> DownloadKeepLimit? {
        keepLimitOverridesByPodcastID[podcastID]
    }

    func resolvedKeepLimit(forPodcastID podcastID: String) -> DownloadKeepLimit {
        keepLimitOverridesByPodcastID[podcastID] ?? defaultKeepLimit
    }

    func detectsAdsInNewEpisodes(forPodcastID podcastID: String, inheritsDefaults: Bool = true) -> Bool {
        let choice = automationOverrides[podcastID] ?? .init()
        return choice.detectsAds(
            defaultDownloads: inheritsDefaults && defaultAutoDownloadsNewEpisodes,
            defaultDetectsAds: inheritsDefaults && defaultDetectsAdsInNewEpisodes
        )
    }

    func detectAdsAfter(forPodcastID podcastID: String) -> Date? {
        guard detectsAdsInNewEpisodes(forPodcastID: podcastID) else { return nil }
        let choice = automationOverrides[podcastID]
        let start = choice?.detectAdsAfter ?? .distantPast
        return choice?.detectsAds == true ? start : max(start, defaultDetectAdsSince ?? .distantPast)
    }

    func detectAdsPendingPodcastID(forEpisodeID episodeID: String) -> String? {
        detectAdsPendingPodcastIDsByEpisodeID[episodeID]
    }

    @discardableResult
    func setDefaultAutoDownload(since start: Date?, modelContext: ModelContext) -> Bool {
        let enablesDownloads = start != nil
        guard enablesDownloads != defaultAutoDownloadsNewEpisodes else { return true }
        return saveDefaults(downloadSince: start, detectAdsSince: nil, modelContext: modelContext)
    }

    @discardableResult
    func setDefaultDetectAds(since start: Date?, modelContext: ModelContext) -> Bool {
        let enablesDetection = start != nil
        guard enablesDetection != defaultDetectsAdsInNewEpisodes else { return true }
        return saveDefaults(
            downloadSince: defaultAutoDownloadSince ?? start,
            detectAdsSince: start,
            modelContext: modelContext
        )
    }

    private func saveDefaults(downloadSince: Date?, detectAdsSince: Date?, modelContext: ModelContext) -> Bool {
        guard downloadSince == nil || defaultKeepLimit != .noLimit else {
            lastErrorMessage = "Choose a Keep Downloaded limit before turning on automatic downloads for all shows."
            return false
        }
        let disabledShows = Set(detectAdsPendingPodcastIDsByEpisodeID.values).filter { id in
            let choice = automationOverrides[id] ?? .init()
            return !choice.detectsAds(defaultDownloads: downloadSince != nil, defaultDetectsAds: detectAdsSince != nil)
        }
        guard persist(
            [
                (Self.defaultAutoDownloadSinceKey, downloadSince.map(Self.encodeWatermark)),
                (Self.defaultDetectAdsSinceKey, detectAdsSince.map(Self.encodeWatermark)),
            ],
            deletingPendingMarkersFor: disabledShows,
            modelContext: modelContext,
            failureDescription: "Unable to update automatic download defaults"
        ) else { return false }

        defaultAutoDownloadSince = downloadSince
        defaultDetectAdsSince = detectAdsSince
        return true
    }

    @discardableResult
    func setAutoDownloadsNewEpisodes(
        _ isEnabled: Bool?,
        forPodcastID podcastID: String,
        watermark: Date? = nil,
        modelContext: ModelContext
    ) -> Bool {
        var choice = automationOverrides[podcastID] ?? .init()
        guard choice.downloads != isEnabled else { return true }
        let returningToDefault = isEnabled == nil && choice.downloads == true
        choice.downloads = isEnabled
        let downloads = isEnabled ?? defaultAutoDownloadsNewEpisodes
        if !downloads, choice.detectsAds == true {
            choice.detectsAds = false
            choice.detectAdsAfter = nil
        }
        let nextWatermark = returningToDefault ? watermarksByPodcastID[podcastID] : watermark
        return saveOverrides(
            choice,
            forPodcastID: podcastID,
            watermark: downloads ? nextWatermark : nil,
            modelContext: modelContext,
            failureDescription: "Unable to update Download New Episodes"
        )
    }

    @discardableResult
    func setDetectsAdsInNewEpisodes(
        _ isEnabled: Bool?,
        forPodcastID podcastID: String,
        downloadWatermark: Date? = nil,
        modelContext: ModelContext
    ) -> Bool {
        var choice = automationOverrides[podcastID] ?? .init()
        guard choice.detectsAds != isEnabled || (isEnabled == true && choice.downloads != true) else { return true }
        if isEnabled == true {
            guard choice.downloads == true || downloadWatermark != nil else { return false }
            choice.downloads = true
            choice.detectAdsAfter = detectAdsAfter(forPodcastID: podcastID)
        } else if isEnabled == false {
            choice.detectAdsAfter = nil
        } else if choice.detectsAds == false {
            choice.detectAdsAfter = defaultDetectsAdsInNewEpisodes ? .now : nil
        }
        choice.detectsAds = isEnabled
        return saveOverrides(
            choice,
            forPodcastID: podcastID,
            watermark: downloadWatermark ?? watermarksByPodcastID[podcastID],
            modelContext: modelContext,
            failureDescription: "Unable to update Detect Ads in New Episodes"
        )
    }

    private func saveOverrides(
        _ choice: NewEpisodeDownloadOverrides,
        forPodcastID podcastID: String,
        watermark: Date?,
        modelContext: ModelContext,
        failureDescription: String
    ) -> Bool {
        let detectsAds = choice.detectsAds(
            defaultDownloads: defaultAutoDownloadsNewEpisodes,
            defaultDetectsAds: defaultDetectsAdsInNewEpisodes
        )
        guard persist(
            Self.automationRows(choice, for: podcastID, watermark: watermark),
            deletingPendingMarkersFor: detectsAds ? [] : [podcastID],
            modelContext: modelContext,
            failureDescription: failureDescription
        ) else { return false }

        automationOverrides[podcastID] = choice == .init() ? nil : choice
        watermarksByPodcastID[podcastID] = watermark
        return true
    }

    private static func overrides(for id: String, in values: [String: String]) -> NewEpisodeDownloadOverrides {
        let download = values[autoDownloadKeyPrefix + id].map { $0 == "true" }
        let detection: Bool?
        if let value = values[detectAdsInNewEpisodesKeyPrefix + id] {
            detection = value == "default" ? nil : value == "true"
        } else {
            // A legacy download-only show lacks the "default" row that opts into scan inheritance.
            detection = download == true ? false : nil
        }
        return NewEpisodeDownloadOverrides(
            downloads: download,
            detectsAds: detection,
            detectAdsAfter: values[detectAdsAfterKeyPrefix + id].flatMap(decodeWatermark)
        )
    }

    private static func automationRows(
        _ choice: NewEpisodeDownloadOverrides, for id: String, watermark: Date?
    ) -> [(key: String, value: String?)] {
        let detection = choice.detectsAds.map(String.init) ?? (choice.downloads == true ? "default" : nil)
        return [
            (autoDownloadKeyPrefix + id, choice.downloads.map(String.init)),
            (autoDownloadWatermarkKeyPrefix + id, watermark.map(encodeWatermark)),
            (detectAdsInNewEpisodesKeyPrefix + id, detection),
            (detectAdsAfterKeyPrefix + id, choice.detectAdsAfter.map(encodeWatermark)),
        ]
    }

    /// Runs unattended, so a success must not clear an error the user has not read yet.
    @discardableResult
    func addDetectAdsPendingMarkers(
        _ podcastIDsByEpisodeID: [String: String],
        modelContext: ModelContext
    ) -> Bool {
        let added = podcastIDsByEpisodeID.filter { episodeID, podcastID in
            detectsAdsInNewEpisodes(forPodcastID: podcastID)
                && detectAdsPendingPodcastIDsByEpisodeID[episodeID] != podcastID
        }
        guard !added.isEmpty else {
            return true
        }
        guard persist(
            added.sorted { $0.key < $1.key }.map { (Self.detectAdsPendingKeyPrefix + $0.key, $0.value) },
            modelContext: modelContext,
            failureDescription: "Unable to record new episodes for ad detection",
            clearsErrorOnSuccess: false
        ) else {
            return false
        }

        detectAdsPendingPodcastIDsByEpisodeID.merge(added) { _, new in new }
        return true
    }

    @discardableResult
    func removeDetectAdsPendingMarkers(
        forEpisodeIDs episodeIDs: some Sequence<String>,
        modelContext: ModelContext
    ) -> Bool {
        let removed = Set(episodeIDs).filter { detectAdsPendingPodcastIDsByEpisodeID[$0] != nil }
        guard !removed.isEmpty else {
            return true
        }
        guard persist(
            removed.sorted().map { (Self.detectAdsPendingKeyPrefix + $0, nil) },
            modelContext: modelContext,
            failureDescription: "Unable to update new episodes for ad detection",
            clearsErrorOnSuccess: false
        ) else {
            return false
        }

        for episodeID in removed {
            detectAdsPendingPodcastIDsByEpisodeID[episodeID] = nil
        }
        return true
    }

    /// Nil deletes the episode's row. Runs unattended, so a success must not clear an error the
    /// user has not read yet.
    @discardableResult
    func updatePauseShorteningDownloadMarks(
        _ changes: [String: PauseShorteningDownloadMark?],
        modelContext: ModelContext
    ) -> Bool {
        guard !changes.isEmpty else {
            return true
        }
        guard persist(
            changes.map { (Self.pauseShorteningDownloadKeyPrefix + $0.key, $0.value?.rawValue) },
            modelContext: modelContext,
            failureDescription: "Unable to record a download for Clever Speed",
            clearsErrorOnSuccess: false
        ) else {
            return false
        }

        for (episodeID, mark) in changes {
            pauseShorteningDownloadMarks[episodeID] = mark
        }
        return true
    }

    /// The surviving download brings its own mark, published here before the migration's save.
    func migratePauseShorteningDownloadMark(
        from oldEpisodeID: String,
        to newEpisodeID: String,
        podcastID: String,
        movedDownload: Bool,
        modelContext: ModelContext
    ) throws {
        let oldMark = pauseShorteningDownloadMarks[oldEpisodeID]
        let newMark = pauseShorteningDownloadMarks[newEpisodeID]
        guard oldMark != nil || newMark != nil else {
            return
        }

        let (survivor, other) = movedDownload ? (oldMark, newMark) : (newMark, oldMark)
        let state = survivor?.state ?? (other?.state == .cancelled ? .cancelled : nil)
        let mark = state.map { PauseShorteningDownloadMark(state: $0, podcastID: podcastID) }
        for episodeID in [oldEpisodeID, newEpisodeID] {
            try LocalPreferenceRecord.deletePreferences(
                forKey: Self.pauseShorteningDownloadKeyPrefix + episodeID,
                modelContext: modelContext
            )
        }
        if let mark {
            try LocalPreferenceRecord.upsert(
                key: Self.pauseShorteningDownloadKeyPrefix + newEpisodeID,
                value: mark.rawValue,
                modelContext: modelContext
            )
        }
        pauseShorteningDownloadMarks[oldEpisodeID] = nil
        pauseShorteningDownloadMarks[newEpisodeID] = mark
    }

    /// Runs unattended, so a success must not clear an error the user has not read yet.
    @discardableResult
    func setAutoDownloadWatermark(
        _ watermark: Date,
        forPodcastID podcastID: String,
        modelContext: ModelContext
    ) -> Bool {
        guard autoDownloadsNewEpisodes(forPodcastID: podcastID) else {
            return false
        }
        guard watermarksByPodcastID[podcastID] != watermark else {
            return true
        }
        guard persist(
            [(Self.autoDownloadWatermarkKeyPrefix + podcastID, Self.encodeWatermark(watermark))],
            modelContext: modelContext,
            failureDescription: "Unable to record new episodes for automatic download",
            clearsErrorOnSuccess: false
        ) else {
            return false
        }

        watermarksByPodcastID[podcastID] = watermark
        return true
    }

    /// Nil (Default) deletes the show's row, so an older duplicate can't
    /// resurface as the winner.
    @discardableResult
    func setKeepLimitOverride(
        _ keepLimit: DownloadKeepLimit?,
        forPodcastID podcastID: String,
        modelContext: ModelContext
    ) -> Bool {
        guard keepLimitOverridesByPodcastID[podcastID] != keepLimit else {
            return true
        }
        guard persist(
            [(Self.keepLimitKeyPrefix + podcastID, keepLimit?.rawValue)],
            modelContext: modelContext,
            failureDescription: "Unable to update Keep Downloaded"
        ) else {
            return false
        }

        keepLimitOverridesByPodcastID[podcastID] = keepLimit
        return true
    }

    @discardableResult
    func setDefaultKeepLimit(_ keepLimit: DownloadKeepLimit, modelContext: ModelContext) -> Bool {
        guard keepLimit != .noLimit || !defaultAutoDownloadsNewEpisodes else {
            lastErrorMessage = "Turn off automatic downloads for all shows before choosing No Limit."
            return false
        }
        guard defaultKeepLimit != keepLimit else {
            return true
        }
        var changes: [(String, String?)] = [(Self.defaultKeepLimitPreferenceKey, keepLimit.rawValue)]
        if defaultKeepLimit == .noLimit {
            // A missing or invalid limit on load must not resurrect stale enrollment when the limit is fixed.
            changes += [(Self.defaultAutoDownloadSinceKey, nil), (Self.defaultDetectAdsSinceKey, nil)]
        }
        guard persist(
            changes,
            modelContext: modelContext,
            failureDescription: "Unable to update Keep Downloaded"
        ) else {
            return false
        }

        defaultKeepLimit = keepLimit
        return true
    }

    @discardableResult
    func setAutoDownloadsRequireWiFi(_ requiresWiFi: Bool, modelContext: ModelContext) -> Bool {
        guard autoDownloadsRequireWiFi != requiresWiFi else {
            return true
        }
        guard persist(
            [(Self.autoDownloadsWiFiOnlyPreferenceKey, String(requiresWiFi))],
            modelContext: modelContext,
            failureDescription: "Unable to update Wi-Fi Only"
        ) else {
            return false
        }

        autoDownloadsRequireWiFi = requiresWiFi
        return true
    }

    @discardableResult
    func setListGrouping(_ grouping: DownloadsListGrouping, modelContext: ModelContext) -> Bool {
        guard listGrouping != grouping else {
            return true
        }
        guard persist(
            [(Self.listGroupingPreferenceKey, grouping.rawValue)],
            modelContext: modelContext,
            failureDescription: "Unable to update Group by Show"
        ) else {
            return false
        }

        listGrouping = grouping
        return true
    }

    @discardableResult
    func removePreferences(forPodcastID podcastID: String, modelContext: ModelContext) -> Bool {
        let markedEpisodeIDs = pauseShorteningDownloadMarks.filter { $0.value.podcastID == podcastID }.keys
        guard persist(
            [
                (Self.autoDownloadKeyPrefix + podcastID, nil),
                (Self.autoDownloadWatermarkKeyPrefix + podcastID, nil),
                (Self.keepLimitKeyPrefix + podcastID, nil),
                (Self.detectAdsInNewEpisodesKeyPrefix + podcastID, nil),
                (Self.detectAdsAfterKeyPrefix + podcastID, nil),
            ] + markedEpisodeIDs.map { (Self.pauseShorteningDownloadKeyPrefix + $0, nil) },
            deletingPendingMarkersFor: [podcastID],
            modelContext: modelContext,
            failureDescription: "Unable to remove this show's download settings"
        ) else {
            return false
        }

        automationOverrides[podcastID] = nil
        watermarksByPodcastID[podcastID] = nil
        keepLimitOverridesByPodcastID[podcastID] = nil
        for episodeID in markedEpisodeIDs {
            pauseShorteningDownloadMarks[episodeID] = nil
        }
        return true
    }

    private func persist(
        _ changes: [(key: String, value: String?)],
        deletingPendingMarkersFor podcastIDs: Set<String> = [],
        modelContext: ModelContext,
        failureDescription: String,
        clearsErrorOnSuccess: Bool = true
    ) -> Bool {
        let context = ModelContext(modelContext.container)
        context.autosaveEnabled = false
        do {
            if !podcastIDs.isEmpty, !podcastIDs.isDisjoint(with: detectAdsPendingPodcastIDsByEpisodeID.values) {
                let markerPrefix = Self.detectAdsPendingKeyPrefix
                let markers = try context.fetch(
                    FetchDescriptor<LocalPreferenceRecord>(
                        predicate: #Predicate { $0.key.starts(with: markerPrefix) }
                    )
                )
                for marker in markers where podcastIDs.contains(marker.value) {
                    context.delete(marker)
                }
            }
            for change in changes {
                if let value = change.value {
                    try LocalPreferenceRecord.upsert(key: change.key, value: value, modelContext: context)
                } else {
                    try LocalPreferenceRecord.deletePreferences(forKey: change.key, modelContext: context)
                }
            }
            try save(context)
            if !podcastIDs.isEmpty {
                detectAdsPendingPodcastIDsByEpisodeID = detectAdsPendingPodcastIDsByEpisodeID.filter {
                    !podcastIDs.contains($0.value)
                }
            }
            if clearsErrorOnSuccess {
                lastErrorMessage = nil
            }
            return true
        } catch {
            lastErrorMessage = "\(failureDescription): \(error.localizedDescription)"
            return false
        }
    }

    private static func identifier(in key: String, prefix: String) -> String? {
        guard key.hasPrefix(prefix) else {
            return nil
        }
        let identifier = String(key.dropFirst(prefix.count))
        return identifier.isEmpty ? nil : identifier
    }

    /// `Double.description` is the shortest text that parses back to the
    /// same value, so a watermark round-trips to the exact instant.
    private static func encodeWatermark(_ date: Date) -> String {
        String(date.timeIntervalSinceReferenceDate)
    }

    private static func decodeWatermark(_ value: String) -> Date? {
        guard let seconds = Double(value), seconds.isFinite else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }
}

extension DownloadSettingsStore: EpisodeIdentitySidecarMigrating {
    func migrateEpisodeSidecars(
        from oldEpisodeID: String, to newEpisodeID: String,
        canonicalPodcastID: String, modelContext: ModelContext
    ) throws {}

    func migrateFeedSidecars(from old: String, to new: String, modelContext: ModelContext) throws {
        let prefixes = [
            Self.autoDownloadKeyPrefix, Self.autoDownloadWatermarkKeyPrefix,
            Self.detectAdsInNewEpisodesKeyPrefix, Self.detectAdsAfterKeyPrefix, Self.keepLimitKeyPrefix,
        ]
        let oldKeys = Set(prefixes.map { $0 + old })
        let keys = oldKeys.union(prefixes.map { $0 + new })
        let marker = Self.detectAdsPendingKeyPrefix
        let rows = try modelContext.fetch(FetchDescriptor<LocalPreferenceRecord>(
            predicate: #Predicate { row in
                keys.contains(row.key) || (row.key.starts(with: marker) && (row.value == old || row.value == new))
            },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        ))
        guard rows.contains(where: { oldKeys.contains($0.key) || $0.value == old }) else { return }
        let values = Dictionary(rows.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        let source = Self.overrides(for: old, in: values)
        let target = Self.overrides(for: new, in: values)
        func merge(_ from: Bool?, _ to: Bool?) -> Bool? {
            from == false || to == false ? false : to ?? from
        }
        var choice = NewEpisodeDownloadOverrides(
            downloads: merge(source.downloads, target.downloads),
            detectsAds: merge(source.detectsAds, target.detectsAds),
            detectAdsAfter: [source.detectAdsAfter, target.detectAdsAfter].compactMap { $0 }.max()
        )
        if let downloads = choice.downloads, choice.detectsAds == true {
            // A scan choice masked by disabled defaults must not borrow the other address's download opt-in.
            choice.detectsAds = downloads && [source, target].contains {
                $0.detectsAds == true && ($0.downloads ?? defaultAutoDownloadsNewEpisodes)
            }
        }
        let watermark = [old, new].compactMap { values[Self.autoDownloadWatermarkKeyPrefix + $0] }
            .compactMap(Self.decodeWatermark).max()
        let limit = [new, old].compactMap { values[Self.keepLimitKeyPrefix + $0] }
            .compactMap(DownloadKeepLimit.init(rawValue:)).first
        let replacements = Self.automationRows(choice, for: new, watermark: watermark)
            + [(Self.keepLimitKeyPrefix + new, limit?.rawValue)]
        for row in rows {
            if row.key.hasPrefix(marker), row.value == new, choice.downloads != false, choice.detectsAds != false {
                continue
            }
            modelContext.delete(row)
        }
        for (key, value) in replacements {
            if let value {
                modelContext.insert(LocalPreferenceRecord(key: key, value: value))
            }
        }
        pendingFeedMigration = modelContext
    }

    func finishEpisodeSidecarMigration(committed: Bool) {
        guard let context = pendingFeedMigration else { return }
        pendingFeedMigration = nil
        guard committed else { return }
        let previousError = lastErrorMessage
        load(modelContext: context)
        lastErrorMessage = lastErrorMessage ?? previousError
    }
}
