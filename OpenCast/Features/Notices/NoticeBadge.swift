import SwiftUI

struct NoticeBadge: View {
    let symbol: String
    let tint: Color
    let size: Double

    var body: some View {
        Image(systemName: symbol)
            .resizable()
            .scaledToFit()
            .fontWeight(.medium)
            .foregroundStyle(tint)
            .frame(width: size * 0.48, height: size * 0.48)
            .frame(width: size, height: size)
            .background(tint.opacity(0.16), in: .circle)
            .accessibilityHidden(true)
    }
}
