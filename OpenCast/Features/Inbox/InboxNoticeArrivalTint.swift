import SwiftUI

struct InboxNoticeArrivalTint: View {
    @State private var opacity = 0.16

    let tint: Color
    let state: InboxNoticeSceneState

    var body: some View {
        tint
            .opacity(opacity)
            .onAppear {
                withAnimation(.easeOut(duration: 0.9)) {
                    opacity = 0
                } completion: {
                    state.showsArrivalTint = false
                }
            }
    }
}
