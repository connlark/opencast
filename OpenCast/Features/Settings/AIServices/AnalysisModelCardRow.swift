import SwiftUI

struct AnalysisModelCardRow: View {
    let card: AnalysisModelCardContent

    var body: some View {
        DisclosureGroup {
            AnalysisModelCardPoints(strengths: card.strengths, weaknesses: card.weaknesses)
                .padding(.vertical, 4)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(card.title)
                    .font(.headline)
                    .foregroundStyle(Color.primary)
                Text("\(card.providerName) · \(card.price)")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(.rect)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("About \(card.title), \(card.providerName). \(card.price)")
        }
    }
}
