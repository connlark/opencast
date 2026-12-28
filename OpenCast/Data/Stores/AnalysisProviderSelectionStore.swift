import Foundation
import Observation
import OpenCastAnalysis
import SwiftData

/// The effective provider and model are derived, never stored: a choice whose key is removed stays
/// stored and comes back with the key.
@Observable
final class AnalysisProviderSelectionStore {
    static let adDetectionPreferenceKey = "aiServices.provider.adDetection"
    static let chaptersSummaryPreferenceKey = "aiServices.provider.chaptersSummary"
    static let adDetectionModelPreferenceKey = "aiServices.model.adDetection"
    static let chaptersSummaryModelPreferenceKey = "aiServices.model.chaptersSummary"
    static let playlistBuilderPreferenceKey = "aiServices.provider.playlistBuilder"
    static let playlistBuilderModelPreferenceKey = "aiServices.model.playlistBuilder"

    nonisolated struct StoredChoice: Equatable, Sendable {
        var provider: AnalysisProvider
        /// `nil`: the provider's default entry applies.
        var modelID: String?
    }

    private(set) var storedChoices: [AnalysisFeature: StoredChoice] = [:]
    private(set) var lastErrorMessage: String?

    @ObservationIgnored private let save: (ModelContext) throws -> Void
    @ObservationIgnored private var loadedFeatures: Set<AnalysisFeature> = []

    init(save: @escaping (ModelContext) throws -> Void = { try $0.save() }) {
        self.save = save
    }

    static func preferenceKey(for feature: AnalysisFeature) -> String {
        switch feature {
        case .adDetection: adDetectionPreferenceKey
        case .chaptersSummary: chaptersSummaryPreferenceKey
        case .playlistBuilder: playlistBuilderPreferenceKey
        }
    }

    static func modelPreferenceKey(for feature: AnalysisFeature) -> String {
        switch feature {
        case .adDetection: adDetectionModelPreferenceKey
        case .chaptersSummary: chaptersSummaryModelPreferenceKey
        case .playlistBuilder: playlistBuilderModelPreferenceKey
        }
    }

    func load(modelContext: ModelContext) {
        loadedFeatures = []
        let context = ModelContext(modelContext.container)
        do {
            var choices: [AnalysisFeature: StoredChoice] = [:]
            let features = AnalysisFeature.allCases.filter { $0 != .playlistBuilder }
            for feature in features {
                choices[feature] = try Self.readChoice(for: feature, modelContext: context)
            }
            storedChoices = choices
            loadedFeatures = Set(features)
            lastErrorMessage = nil
        } catch {
            storedChoices = [:]
            lastErrorMessage = "Unable to load AI Services providers: \(error.localizedDescription)"
        }
    }

    /// Reads a feature not loaded yet, once until `load` runs again.
    func loadChoice(for feature: AnalysisFeature, modelContext: ModelContext) {
        guard !loadedFeatures.contains(feature) else {
            return
        }
        do {
            let context = ModelContext(modelContext.container)
            storedChoices[feature] = try Self.readChoice(for: feature, modelContext: context)
            loadedFeatures.insert(feature)
        } catch {
            lastErrorMessage = "Unable to load AI Services providers: \(error.localizedDescription)"
        }
    }

    private static func readChoice(for feature: AnalysisFeature, modelContext: ModelContext) throws -> StoredChoice? {
        let provider = try LocalPreferenceRecord.preference(
            forKey: preferenceKey(for: feature),
            modelContext: modelContext
        )?.value
        let modelID = try LocalPreferenceRecord.preference(
            forKey: modelPreferenceKey(for: feature),
            modelContext: modelContext
        )?.value
        return provider.flatMap(AnalysisProvider.init(rawValue:)).map {
            StoredChoice(provider: $0, modelID: modelID)
        }
    }

    func storedChoice(for feature: AnalysisFeature) -> StoredChoice? {
        storedChoices[feature]
    }

    @discardableResult
    func select(_ model: AnalysisModelIdentity, for feature: AnalysisFeature, modelContext: ModelContext) -> Bool {
        if model.provider == .custom, feature == .playlistBuilder || model.modelID != "custom" { return false }
        let choice = StoredChoice(provider: model.provider, modelID: model.modelID)
        guard storedChoices[feature] != choice else {
            return true
        }
        let context = ModelContext(modelContext.container)
        context.autosaveEnabled = false
        do {
            try LocalPreferenceRecord.upsert(
                key: Self.preferenceKey(for: feature),
                value: model.provider.rawValue,
                modelContext: context
            )
            try LocalPreferenceRecord.upsert(
                key: Self.modelPreferenceKey(for: feature),
                value: model.modelID,
                modelContext: context
            )
            try save(context)
        } catch {
            lastErrorMessage = "Unable to update the AI Services model: \(error.localizedDescription)"
            return false
        }
        storedChoices[feature] = choice
        lastErrorMessage = nil
        return true
    }

    func eligibleProviders(
        for feature: AnalysisFeature,
        presences: [AnalysisProvider: AnalysisKeyPresence],
        snapshot: AnalysisPolicySnapshot
    ) -> [AnalysisProvider] {
        AnalysisProvider.allCases.filter { provider in
            (presences[provider] ?? AnalysisKeyPresence.none).isSaved
                && snapshot.modelEntry(for: feature, provider: provider) != nil
        }
    }

    /// Each eligible provider's default entry, then its additional entries.
    func modelOptions(
        for feature: AnalysisFeature,
        presences: [AnalysisProvider: AnalysisKeyPresence],
        snapshot: AnalysisPolicySnapshot
    ) -> [AnalysisModelEntry] {
        eligibleProviders(for: feature, presences: presences, snapshot: snapshot).flatMap { provider in
            if provider == .custom {
                return snapshot.customModel(for: feature).map { [$0] } ?? []
            }
            return snapshot.modelEntries(for: feature, provider: provider)
        }
    }

    func effectiveProvider(
        for feature: AnalysisFeature,
        presences: [AnalysisProvider: AnalysisKeyPresence],
        snapshot: AnalysisPolicySnapshot
    ) -> AnalysisProvider? {
        Self.effectiveProvider(
            stored: storedChoices[feature]?.provider,
            eligible: eligibleProviders(for: feature, presences: presences, snapshot: snapshot)
        )
    }

    func effectiveModel(
        for feature: AnalysisFeature,
        presences: [AnalysisProvider: AnalysisKeyPresence],
        snapshot: AnalysisPolicySnapshot
    ) -> AnalysisModelEntry? {
        effectiveProvider(for: feature, presences: presences, snapshot: snapshot).flatMap { provider in
            Self.effectiveModel(for: feature, provider: provider, stored: storedChoices[feature], snapshot: snapshot)
        }
    }

    /// Google comes after the stored choice because it is the trial's provider.
    static func effectiveProvider(stored: AnalysisProvider?, eligible: [AnalysisProvider]) -> AnalysisProvider? {
        if let stored, eligible.contains(stored) {
            return stored
        }
        return AnalysisProvider.allCases.first { eligible.contains($0) }
    }

    /// The stored model applies only under its own provider and while the snapshot lists it, so a
    /// fallback provider never picks up a same-named model.
    nonisolated static func effectiveModel(
        for feature: AnalysisFeature,
        provider: AnalysisProvider,
        stored: StoredChoice?,
        snapshot: AnalysisPolicySnapshot
    ) -> AnalysisModelEntry? {
        if provider != .custom, let stored, stored.provider == provider, let modelID = stored.modelID,
           let entry = snapshot.modelEntries(for: feature, provider: provider).first(where: { $0.modelID == modelID }) {
            return entry
        }
        return snapshot.modelEntry(for: feature, provider: provider)
    }
}
