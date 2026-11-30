import SwiftUI

struct PlaylistBuilderExampleRow: View {
    let example: String
    let systemImage: String
    @Binding var text: String

    var body: some View {
        Button(action: useExample) {
            HStack(spacing: 12) {
                Label {
                    Text(example)
                        .foregroundStyle(Color.primary)
                } icon: {
                    Image(systemName: systemImage)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.left")
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private func useExample() {
        text = example
    }
}
