import OpenCastAnalysis
import SwiftUI

struct SettingsAIServicesUsageSection: View {
    @Environment(OpenCastAppModel.self) private var appModel

    var body: some View {
        Section {
            ForEach(AnalysisProvider.allCases, id: \.self) { provider in
                usageRow(for: provider)
            }
        } header: {
            Text(AIServicesCopy.usageHeader)
        } footer: {
            Text(AIServicesCopy.usageFooter)
        }
    }

    private func cost(_ dollars: Double?) -> String {
        guard let dollars else { return "" }
        let amount = dollars.formatted(.currency(code: "USD").precision(.fractionLength(2...6)))
        return " · \(amount)"
    }

    private func usageRow(for provider: AnalysisProvider) -> some View {
        let usage = appModel.analysisUsage.usage(for: provider)

        return VStack(alignment: .leading, spacing: 4) {
            Text(provider.displayName)
            Group {
                if let lastRun = usage.lastRun {
                    Text(
                        AIServicesCopy.usageLastRun(
                            inputTokens: lastRun.inputTokens,
                            outputTokens: lastRun.outputTokens,
                            date: lastRun.at
                        ) + cost(lastRun.costUSD)
                    )
                    Text(
                        AIServicesCopy.usageMonth(
                            inputTokens: usage.monthInputTokens,
                            outputTokens: usage.monthOutputTokens
                        ) + cost(usage.monthCostUSD)
                    )
                } else {
                    Text(AIServicesCopy.usageEmpty)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("AI Services Usage \(provider.rawValue)")
    }
}
