import SwiftUI

struct AnalysisModelCardPoints: View {
    let strengths: [String]
    let weaknesses: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(strengths.indices, id: \.self) { index in
                Label {
                    Text(strengths[index])
                } icon: {
                    Image(systemName: "plus.circle")
                        .foregroundStyle(.green)
                }
                .accessibilityLabel(AIServicesCopy.strength(strengths[index]))
            }
            ForEach(weaknesses.indices, id: \.self) { index in
                Label {
                    Text(weaknesses[index])
                } icon: {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.orange)
                }
                .accessibilityLabel(AIServicesCopy.weakness(weaknesses[index]))
            }
        }
        .font(.subheadline)
        .labelStyle(.titleAndIcon)
        // A form row sized its height before this wrapped, truncating a two-line point.
        .fixedSize(horizontal: false, vertical: true)
    }
}
