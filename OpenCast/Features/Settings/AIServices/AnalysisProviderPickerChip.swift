import OpenCastAnalysis
import SwiftUI

struct AnalysisProviderPickerChip: View {
    let feature: AnalysisFeature
    /// The entries of providers with a saved key, in display order.
    let options: [AnalysisModelEntry]
    let selection: AnalysisModelEntry?
    let onSelect: (AnalysisModelIdentity) -> Void

    var body: some View {
        if let selection {
            Menu {
                Picker(AIServicesCopy.pickerLabel(feature), selection: binding(selected: selection.identity)) {
                    ForEach(options, id: \.identity) { option in
                        Text(title(for: option))
                            .tag(option.identity)
                    }
                }
            } label: {
                AnalysisProviderChipLabel(title: title(for: selection), isInteractive: true)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel(AIServicesCopy.pickerLabel(feature))
            .accessibilityValue(title(for: selection))
            .accessibilityInputLabels([AIServicesCopy.pickerLabel(feature), selection.label])
            .accessibilityIdentifier("AI Services Picker \(feature.rawValue)")
        } else {
            AnalysisProviderChipLabel(title: AIServicesCopy.noKey, isInteractive: false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(AIServicesCopy.pickerLabel(feature))
                .accessibilityValue(AIServicesCopy.noKey)
                .accessibilityIdentifier("AI Services Picker \(feature.rawValue)")
        }
    }

    private func title(for entry: AnalysisModelEntry) -> String {
        entry.provider == .custom ? "Custom · Untested" : entry.label
    }

    /// Re-picking the checked model calls `onSelect` too, which makes the
    /// effective model the stored choice.
    private func binding(selected: AnalysisModelIdentity) -> Binding<AnalysisModelIdentity> {
        Binding {
            selected
        } set: { model in
            onSelect(model)
        }
    }
}
