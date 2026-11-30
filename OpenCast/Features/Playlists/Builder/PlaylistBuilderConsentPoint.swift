import SwiftUI

struct PlaylistBuilderConsentPoint<Content: View>: View {
    @ScaledMetric(relativeTo: .title2) private var glyphWidth = 32.0

    let systemImage: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: glyphWidth)
                .accessibilityHidden(true)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}
