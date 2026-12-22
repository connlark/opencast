import SwiftUI

struct NoticeDetailSheet: View {
    let notice: Notice
    let onAct: () -> Void
    let onDismissNotice: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 14) {
                    NoticeBadge(symbol: notice.symbol, tint: notice.kind.tint, size: 84)
                    VStack(spacing: 4) {
                        Text(notice.title)
                            .font(.title2)
                            .bold()
                            .accessibilityAddTraits(.isHeader)
                        Text("opencast")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(notice.body)
                        .frame(maxWidth: 360)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.top, 36)
                .padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)

            VStack(spacing: 6) {
                Button(action: onAct) {
                    Text(notice.primaryTitle)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)

                Button(action: onDismissNotice) {
                    Text("Not Now")
                        .bold()
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
    }
}

#Preview {
    Text("Inbox")
        .sheet(isPresented: .constant(true)) {
            if let notice = NoticeUITestFixtures.notice(ruleID: "accurate-model-tip") {
                NoticeDetailSheet(notice: notice, onAct: {}, onDismissNotice: {})
                    .presentationDetents([.medium, .large])
            }
        }
}
