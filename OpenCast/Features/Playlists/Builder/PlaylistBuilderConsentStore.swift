import Foundation
import Observation
import OpenCastAnalysis
import SwiftData

/// One device-local row per provider, read when a session prepares and never at launch.
@Observable
final class PlaylistBuilderConsentStore {
    private(set) var lastErrorMessage: String?

    private var granted: [AnalysisProvider: Bool] = [:]
    /// Withdrawn in this process: a row a failed delete left behind is never read back as consent.
    @ObservationIgnored private var withdrawn: Set<AnalysisProvider> = []
    @ObservationIgnored private let save: (ModelContext) throws -> Void

    private static let grantedValue = "granted"

    init(save: @escaping (ModelContext) throws -> Void = { try $0.save() }) {
        self.save = save
    }

    static func preferenceKey(for provider: AnalysisProvider) -> String {
        "aiServices.playlistBuilderConsent.\(provider.rawValue)"
    }

    /// What was last read or set; false before any read.
    func isGranted(_ provider: AnalysisProvider) -> Bool {
        granted[provider] ?? false
    }

    func isGranted(_ provider: AnalysisProvider, modelContext: ModelContext) -> Bool {
        guard !withdrawn.contains(provider) else {
            granted[provider] = false
            return false
        }
        let record = try? LocalPreferenceRecord.preference(
            forKey: Self.preferenceKey(for: provider),
            modelContext: ModelContext(modelContext.container)
        )
        let isGranted = record?.value == Self.grantedValue
        granted[provider] = isGranted
        return isGranted
    }

    func grant(_ provider: AnalysisProvider, modelContext: ModelContext) {
        let context = ModelContext(modelContext.container)
        context.autosaveEnabled = false
        do {
            try LocalPreferenceRecord.upsert(
                key: Self.preferenceKey(for: provider),
                value: Self.grantedValue,
                modelContext: context
            )
            try save(context)
            withdrawn.remove(provider)
            granted[provider] = true
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "Unable to save your consent: \(error.localizedDescription)"
        }
    }

    /// Whether the row was removed. Consent is withdrawn in memory first and stays withdrawn for
    /// this process until a grant, whether or not the delete saves.
    @discardableResult
    func withdraw(_ provider: AnalysisProvider, modelContext: ModelContext) -> Bool {
        granted[provider] = false
        withdrawn.insert(provider)
        let context = ModelContext(modelContext.container)
        context.autosaveEnabled = false
        do {
            try LocalPreferenceRecord.deletePreferences(
                forKey: Self.preferenceKey(for: provider),
                modelContext: context
            )
            try save(context)
            lastErrorMessage = nil
            return true
        } catch {
            lastErrorMessage = "Unable to withdraw your consent: \(error.localizedDescription)"
            return false
        }
    }

    func resetAfterDataNuke() {
        granted = [:]
    }
}
