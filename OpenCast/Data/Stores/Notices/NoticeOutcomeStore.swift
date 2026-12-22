import Foundation
import SwiftData

struct NoticeOutcomeStore {
    private static let showsTipsPreferenceKey = "notices.showTips"
    private static let outcomesPreferenceKey = "notices.outcomes"

    private let save: (ModelContext) throws -> Void

    init(save: @escaping (ModelContext) throws -> Void = { try $0.save() }) {
        self.save = save
    }

    func showsTips(modelContext: ModelContext) throws -> Bool {
        guard let value = try storedValue(forKey: Self.showsTipsPreferenceKey, modelContext: modelContext) else {
            return true
        }
        guard let showsTips = Bool(value) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return showsTips
    }

    func saveShowsTips(_ showsTips: Bool, modelContext: ModelContext) throws {
        try persist(String(showsTips), forKey: Self.showsTipsPreferenceKey, modelContext: modelContext)
    }

    func outcomes(modelContext: ModelContext) throws -> [NoticeOutcome] {
        guard let value = try storedValue(forKey: Self.outcomesPreferenceKey, modelContext: modelContext) else {
            return []
        }
        return try JSONDecoder().decode([NoticeOutcome].self, from: Data(value.utf8))
    }

    func saveOutcomes(_ outcomes: [NoticeOutcome], modelContext: ModelContext) throws {
        let data = try JSONEncoder().encode(outcomes)
        try persist(String(decoding: data, as: UTF8.self), forKey: Self.outcomesPreferenceKey, modelContext: modelContext)
    }

    private func storedValue(forKey key: String, modelContext: ModelContext) throws -> String? {
        try LocalPreferenceRecord.preference(
            forKey: key,
            modelContext: ModelContext(modelContext.container)
        )?.value
    }

    private func persist(_ value: String, forKey key: String, modelContext: ModelContext) throws {
        let context = ModelContext(modelContext.container)
        context.autosaveEnabled = false
        try LocalPreferenceRecord.upsert(key: key, value: value, modelContext: context)
        try save(context)
    }
}
