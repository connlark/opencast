import SwiftUI

struct PlaylistBuilderDraftName: View {
    private static let identifier = "Playlist Builder Draft Name"

    @FocusState private var isFieldFocused: Bool
    @State private var isRenaming = false
    @State private var text = ""

    let name: String
    let isCentered: Bool
    let onRename: (String) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if isRenaming {
                TextField(PlaylistOrganizerCopy.proposalTitlePlaceholder, text: $text)
                    .multilineTextAlignment(isCentered ? .center : .leading)
                    .submitLabel(.done)
                    .focused($isFieldFocused)
                    .onSubmit(commit)
                    .onAppear(perform: focusField)
                    .accessibilityIdentifier(Self.identifier)
            } else {
                Text(name)
                    .multilineTextAlignment(isCentered ? .center : .leading)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(Self.identifier)

                Button(action: startRenaming) {
                    Label(PlaylistBuilderCopy.rename, systemImage: "pencil")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(Color.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                // The tap area stays 44 points; the name's line keeps the text's height.
                .padding(.vertical, -12)
            }
        }
        .frame(maxWidth: .infinity, alignment: isCentered ? .center : .leading)
        .onChange(of: isFieldFocused) { _, isFocused in
            if !isFocused {
                commit()
            }
        }
        .onChange(of: text, renameAsTyped)
    }

    /// Save reads the session's name, and can be tapped while the field still has focus.
    private func renameAsTyped(_ old: String, _ new: String) {
        guard isRenaming else {
            return
        }
        let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != name {
            onRename(trimmed)
        }
    }

    private func startRenaming() {
        text = name
        isRenaming = true
    }

    private func focusField() {
        isFieldFocused = true
    }

    private func commit() {
        guard isRenaming else {
            return
        }
        isRenaming = false
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != name {
            onRename(trimmed)
        }
    }
}
