import SwiftUI

struct TranscriptionModelToastLabel: View {
    let title: String
    let detail: String
    let systemImage: String
    let glyphColor: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isAnimating = false

    var body: some View {
        HStack(spacing: 14) {
            WhisperModelInstallWaveformView(isAnimating: isAnimating, reduceMotion: reduceMotion)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)

                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(glyphColor)
                .scaleEffect(reduceMotion ? 1 : (isAnimating ? 1.16 : 0.9))
                .opacity(reduceMotion ? 1 : (isAnimating ? 1 : 0.7))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .onAppear(perform: startAnimation)
        .onDisappear(perform: stopAnimation)
    }

    private func startAnimation() {
        guard !reduceMotion else {
            return
        }

        withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
            isAnimating = true
        }
    }

    private func stopAnimation() {
        isAnimating = false
    }
}
