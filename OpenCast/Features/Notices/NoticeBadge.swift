import SwiftUI

struct NoticeBadge: View {
    static let tint = Color.blue

    let symbol: String
    let size: Double

    var body: some View {
        Image(systemName: symbol)
            .resizable()
            .scaledToFit()
            .fontWeight(.medium)
            .foregroundStyle(Self.tint)
            .frame(width: size * 0.48, height: size * 0.48)
            .frame(width: size, height: size)
            .background(Self.tint.opacity(0.16), in: .circle)
            .accessibilityHidden(true)
    }
}
