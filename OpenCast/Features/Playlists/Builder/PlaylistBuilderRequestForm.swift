import OpenCastAnalysis
import SwiftUI

struct PlaylistBuilderRequestForm: View {
    @Binding var text: String
    let characterLimit: Int
    let provider: AnalysisProvider
    let modelLabel: String?
    let keyState: PlaylistBuilderKeyState?

    @FocusState private var isFieldFocused: Bool

    var body: some View {
        if keyState == .freeTier {
            form
                .safeAreaBar(edge: .bottom) {
                    PlaylistBuilderFreeTierSentence()
                }
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            Section {
                TextField(PlaylistBuilderCopy.requestPrompt, text: $text, axis: .vertical)
                    .lineLimit(3...8)
                    .focused($isFieldFocused)
                    .accessibilityIdentifier("Playlist Builder Request Field")
                AnalysisProviderPickerRow(title: provider.shortName) {
                    if let modelLabel {
                        PlaylistBuilderModelChip(title: modelLabel)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(provider.shortName)
                .accessibilityValue(modelLabel ?? "")
            } footer: {
                PlaylistBuilderRequestDisclosure(provider: provider)
            }

            if keyState != .freeTier {
                Section {
                    PlaylistBuilderExampleRow(example: PlaylistBuilderCopy.exampleNewsShows, systemImage: "newspaper", text: $text)
                    PlaylistBuilderExampleRow(example: PlaylistBuilderCopy.exampleCatchUp, systemImage: "clock", text: $text)
                    PlaylistBuilderExampleRow(example: PlaylistBuilderCopy.exampleOneTopic, systemImage: "magnifyingglass", text: $text)
                    PlaylistBuilderExampleRow(example: PlaylistBuilderCopy.exampleUnfinished, systemImage: "hourglass", text: $text)
                } header: {
                    Text(PlaylistBuilderCopy.examplesHeader)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: text) { _, newText in
            capText(newText)
        }
        .task {
            if keyState == nil {
                isFieldFocused = true
            }
        }
    }

    /// A limit of 0 means none is known yet; capping to it would empty the field.
    private func capText(_ newText: String) {
        guard characterLimit > 0, newText.count > characterLimit else {
            return
        }
        text = String(newText.prefix(characterLimit))
    }
}
