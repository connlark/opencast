import OpenCastAnalysis
import SwiftUI

struct PlaylistBuilderKeyStateLine: View {
    let state: PlaylistBuilderKeyState
    let provider: AnalysisProvider

    var body: some View {
        if let sentence {
            Text("\(Image(systemName: "exclamationmark.circle")) \(sentence)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .accessibilityLabel(sentence)
                .padding(.horizontal, 32)
                .padding(.top, 8)
        }
    }

    private var sentence: String? {
        switch state {
        case .freeTier:
            nil
        case .unconfirmed:
            PlaylistBuilderCopy.billingUnconfirmed
        case .unreadable:
            PlaylistBuilderCopy.keyUnreadableLine
        case .removed:
            PlaylistBuilderCopy.keyRemovedLine(provider)
        }
    }
}
