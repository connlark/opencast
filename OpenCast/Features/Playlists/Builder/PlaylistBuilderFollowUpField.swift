import SwiftUI

struct PlaylistBuilderFollowUpField: View {
    nonisolated enum Kind: Equatable, Sendable {
        case change
        case request
    }

    @Binding var text: String
    let kind: Kind
    let characterLimit: Int
    let modelLabel: String
    let onSend: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            switch kind {
            case .change:
                changeField
                Label(PlaylistBuilderCopy.builtWith(modelLabel), systemImage: "wand.and.sparkles")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .request:
                requestField
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, kind == .change ? 6 : 16)
        .onChange(of: text) { _, newText in
            if characterLimit > 0, newText.count > characterLimit {
                text = String(newText.prefix(characterLimit))
            }
        }
    }

    private var changeField: some View {
        HStack(alignment: .bottom, spacing: 4) {
            TextField(PlaylistBuilderCopy.followUpPrompt, text: $text, axis: .vertical)
                .lineLimit(1...4)
                .padding(.leading, 18)
                .padding(.vertical, 14)
                .accessibilityIdentifier("Playlist Builder Follow-Up Field")

            Button(action: onSend) {
                Label(PlaylistBuilderCopy.send, systemImage: "arrow.up.circle.fill")
                    .labelStyle(.iconOnly)
                    .font(.title)
                    .foregroundStyle(canSend ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .padding(.trailing, 4)
            .padding(.bottom, 4)
        }
        .frame(minHeight: 52)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26))
    }

    private var requestField: some View {
        GlassEffectContainer {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(PlaylistBuilderCopy.requestPrompt, text: $text, axis: .vertical)
                    .lineLimit(1...4)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(minHeight: 52)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26))
                    .accessibilityIdentifier("Playlist Builder Request Field")

                Button(PlaylistBuilderCopy.build, action: onSend)
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(!canSend)
                    .accessibilityIdentifier("Playlist Builder Build")
            }
        }
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
