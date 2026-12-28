import Foundation
import Observation
import OpenCastAnalysis
import SwiftData

/// A month rollover is a read projection against `currentMonth`: the stored bucket is never
/// rewritten on read.
@Observable
final class AnalysisUsageStore {
    private(set) var currentMonth: String
    private(set) var lastErrorMessage: String?
    private var stored: [AnalysisProvider: AnalysisProviderUsage] = [:]

    @ObservationIgnored private let save: (ModelContext) throws -> Void
    @ObservationIgnored private let now: () -> Date

    init(
        save: @escaping (ModelContext) throws -> Void = { try $0.save() },
        now: @escaping () -> Date = { Date.now }
    ) {
        self.save = save
        self.now = now
        currentMonth = Self.month(of: now())
    }

    static func preferenceKey(for provider: AnalysisProvider) -> String {
        "aiServices.usage.\(provider.rawValue)"
    }

    nonisolated static func month(of date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = calendar.dateComponents([.year, .month], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 0
        return "\(year)-\(month < 10 ? "0" : "")\(month)"
    }

    func load(modelContext: ModelContext) {
        let context = ModelContext(modelContext.container)
        var loaded: [AnalysisProvider: AnalysisProviderUsage] = [:]
        do {
            for provider in AnalysisProvider.allCases {
                // A record that no longer decodes is dropped; the next run writes a fresh one.
                guard let value = try LocalPreferenceRecord.preference(
                    forKey: Self.preferenceKey(for: provider),
                    modelContext: context
                )?.value,
                    let usage = try? JSONDecoder().decode(AnalysisProviderUsage.self, from: Data(value.utf8))
                else {
                    continue
                }
                loaded[provider] = usage
            }
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "Unable to load AI Services usage: \(error.localizedDescription)"
        }
        stored = loaded
        refreshCurrentMonth()
    }

    func refreshCurrentMonth() {
        let month = Self.month(of: now())
        guard month != currentMonth else {
            return
        }
        currentMonth = month
    }

    func usage(for provider: AnalysisProvider) -> AnalysisProviderUsage {
        guard var usage = stored[provider] else {
            return AnalysisProviderUsage(lastRun: nil, month: currentMonth, monthInputTokens: 0, monthOutputTokens: 0)
        }
        if usage.month != currentMonth {
            usage.month = currentMonth
            usage.monthInputTokens = 0
            usage.monthOutputTokens = 0
            usage.monthCostUSD = nil
        }
        return usage
    }

    func record(_ run: AnalysisRunRecord, modelContext: ModelContext) -> Bool {
        record(
            provider: run.provider,
            feature: run.feature,
            inputTokens: Int(clamping: run.inputTokens),
            outputTokens: Int(clamping: run.outputTokens),
            costUSD: run.costUSD,
            at: now(),
            runID: run.id,
            modelContext: modelContext
        )
    }

    /// With a `runID` the counts are the run's totals so far, and only the part not counted before
    /// is added. `at` is clamped to now, and a bucket or last run already ahead of the clock is
    /// replaced, so a skewed clock never pins the bucket in the future.
    @discardableResult
    func record(
        provider: AnalysisProvider,
        feature: AnalysisFeature,
        inputTokens: Int,
        outputTokens: Int,
        costUSD: Double? = nil,
        at: Date,
        runID: String? = nil,
        modelContext: ModelContext
    ) -> Bool {
        let totalInput = max(inputTokens, 0)
        let totalOutput = max(outputTokens, 0)
        let counted = runID.flatMap { runID in stored[provider]?.recentRuns?.first { $0.id == runID } }
        let input = max(totalInput - (counted?.inputTokens ?? 0), 0)
        let output = max(totalOutput - (counted?.outputTokens ?? 0), 0)
        let totalCost = costUSD.flatMap { cost in
            cost.isFinite && cost >= 0 ? max(cost, counted?.costUSD ?? 0) : nil
        } ?? counted?.costUSD
        let addedCost = totalCost.map { $0 - (counted?.costUSD ?? 0) }
        if counted != nil, input == 0, output == 0, counted?.costUSD == totalCost {
            return true
        }
        refreshCurrentMonth()
        let stamp = min(at, now())
        let month = Self.month(of: stamp)
        var usage = stored[provider]
            ?? AnalysisProviderUsage(lastRun: nil, month: month, monthInputTokens: 0, monthOutputTokens: 0)
        if usage.month > currentMonth {
            usage.month = month
            usage.monthInputTokens = 0
            usage.monthOutputTokens = 0
            usage.monthCostUSD = nil
        }
        if let lastRun = usage.lastRun, lastRun.at > now() {
            usage.lastRun = nil
        }
        if month == usage.month {
            usage.monthInputTokens = Self.saturatingSum(usage.monthInputTokens, input)
            usage.monthOutputTokens = Self.saturatingSum(usage.monthOutputTokens, output)
            if let addedCost {
                usage.monthCostUSD = min((usage.monthCostUSD ?? 0) + addedCost, .greatestFiniteMagnitude)
            }
        } else if month > usage.month {
            usage.month = month
            usage.monthInputTokens = input
            usage.monthOutputTokens = output
            usage.monthCostUSD = addedCost
        }
        // A run recorded again under its id may restate its own totals at the same instant.
        if usage.lastRun.map({ stamp > $0.at || (counted != nil && stamp.timeIntervalSinceReferenceDate >= $0.at.timeIntervalSinceReferenceDate) }) ?? true {
            usage.lastRun = AnalysisProviderUsage.Run(
                feature: feature.rawValue,
                inputTokens: totalInput,
                outputTokens: totalOutput,
                at: stamp,
                costUSD: totalCost
            )
        }
        if let runID {
            var recent = (usage.recentRuns ?? []).filter { $0.id != runID }
            recent.append(AnalysisProviderUsage.CountedRun(
                id: runID,
                inputTokens: max(totalInput, counted?.inputTokens ?? 0),
                outputTokens: max(totalOutput, counted?.outputTokens ?? 0),
                costUSD: totalCost
            ))
            usage.recentRuns = Array(recent.suffix(AnalysisProviderUsage.recentRunLimit))
        }
        guard persist(usage, for: provider, modelContext: modelContext) else {
            return false
        }
        stored[provider] = usage
        return true
    }

    private func persist(_ usage: AnalysisProviderUsage, for provider: AnalysisProvider, modelContext: ModelContext) -> Bool {
        let context = ModelContext(modelContext.container)
        context.autosaveEnabled = false
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(usage)
            try LocalPreferenceRecord.upsert(
                key: Self.preferenceKey(for: provider),
                value: String(decoding: data, as: UTF8.self),
                modelContext: context
            )
            try save(context)
            lastErrorMessage = nil
            return true
        } catch {
            lastErrorMessage = "Unable to update AI Services usage: \(error.localizedDescription)"
            return false
        }
    }

    private static func saturatingSum(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }
}
