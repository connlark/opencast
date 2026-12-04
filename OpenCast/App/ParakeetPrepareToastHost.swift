import SwiftUI

struct ParakeetPrepareToastHost: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isExplanationPresented = false

    var body: some View {
        let isToastPresented = appModel.parakeetPreparer.isToastPresented

        VStack {
            if isToastPresented {
                ParakeetPrepareToast(onExplain: explain)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.bouncy, value: isToastPresented)
        .onChange(of: isToastPresented) { _, isPresented in
            if isPresented {
                AccessibilityNotification.Announcement(ParakeetPrepareToast.accessibilityAnnouncement).post()
            }
        }
        .alert(ParakeetPrepareToast.title, isPresented: $isExplanationPresented) {
        } message: {
            Text(ParakeetPrepareToast.explanation)
        }
    }

    private func explain() {
        isExplanationPresented = true
        appModel.parakeetPreparer.dismissToast()
    }
}
