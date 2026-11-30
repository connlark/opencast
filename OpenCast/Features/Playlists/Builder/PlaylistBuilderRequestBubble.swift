import SwiftUI

struct PlaylistBuilderRequestBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.tint.quaternary, in: .rect(cornerRadius: 18))
            .padding(.leading, 56)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 0, trailing: 0))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}
