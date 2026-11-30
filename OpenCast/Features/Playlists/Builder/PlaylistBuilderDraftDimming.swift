import SwiftUI

struct PlaylistBuilderDraftDimming: ViewModifier {
    let isDimmed: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isDimmed ? 0.45 : 1)
            .saturation(isDimmed ? 0 : 1)
            .disabled(isDimmed)
            .deleteDisabled(isDimmed)
            .moveDisabled(isDimmed)
    }
}
