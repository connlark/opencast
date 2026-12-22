import SwiftUI

struct NoticeRowContent: View {
    let notice: Notice
    let showsChevron: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            NoticeBadge(symbol: notice.symbol, tint: notice.kind.tint, size: 56)

            VStack(alignment: .leading, spacing: 6) {
                Text(notice.title)
                    .font(.headline)
                    .lineLimit(2)
                Text("opencast")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(notice.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote)
                    .bold()
                    .foregroundStyle(.tertiary)
                    .frame(width: 34, height: 34)
            }
        }
        .padding(.vertical, 8)
        .contentShape(.rect)
    }
}
