import SwiftUI

struct InboxNoticeButtonStyle: ButtonStyle {
    @Binding var isPressed: Bool
    var pressedOpacity = 0.5

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? pressedOpacity : 1)
            .onChange(of: configuration.isPressed) { _, isPressed in
                self.isPressed = isPressed
            }
    }
}
