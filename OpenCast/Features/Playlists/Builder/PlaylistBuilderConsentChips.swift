import SwiftUI

struct PlaylistBuilderConsentChips: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        FlowLayout(spacing: 6, alignment: .leading) {
            ForEach(PlaylistBuilderCopy.consentSentItems, id: \.self) { item in
                Text(item)
                    .font(.footnote)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.fill.tertiary, in: chipShape)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var chipShape: AnyShape {
        dynamicTypeSize.isAccessibilitySize
            ? AnyShape(RoundedRectangle(cornerRadius: 12))
            : AnyShape(Capsule())
    }
}
