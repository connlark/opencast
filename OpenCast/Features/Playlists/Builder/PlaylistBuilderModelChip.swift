import SwiftUI

struct PlaylistBuilderModelChip: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: "cpu")
                .foregroundStyle(.tint)
        }
        .labelStyle(.titleAndIcon)
        .font(.subheadline)
        .lineLimit(2)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: glassShape)
    }

    private var glassShape: AnyShape {
        dynamicTypeSize.isAccessibilitySize
            ? AnyShape(RoundedRectangle(cornerRadius: 22))
            : AnyShape(Capsule())
    }
}
