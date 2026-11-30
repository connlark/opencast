import OpenCastAnalysis
import SwiftUI

struct PlaylistBuilderBottomBar: View {
    let bottom: PlaylistBuilderBottom
    @Binding var text: String
    let characterLimit: Int
    let provider: AnalysisProvider
    let modelLabel: String
    let actions: PlaylistBuilderBottomActions

    var body: some View {
        switch bottom {
        case .consent:
            consentButtons
        case .stop(let isStopping):
            Button(PlaylistBuilderCopy.stop, systemImage: "stop.fill", action: actions.stop)
                .labelStyle(.titleAndIcon)
                .buttonStyle(.glass)
                .controlSize(.large)
                .disabled(isStopping)
                .accessibilityIdentifier("Playlist Builder Stop")
                .padding()
        case .openSettings:
            openSettingsButton
                .padding()
        case .tryAgainOnNewSession(let prominent):
            tryAgainButton(prominent: prominent, action: actions.tryAgainOnNewSession)
                .padding()
        case .newRequest(let line):
            VStack(spacing: 0) {
                if let line {
                    lineText(line)
                }
                Button(PlaylistBuilderCopy.newRequest, action: actions.newRequest)
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("Playlist Builder New Request")
                    .padding()
            }
        case .nothing:
            Color.clear
                .frame(height: 0)
        case .tryAgain:
            tryAgainButton(prominent: true, action: actions.tryAgain)
                .padding()
        case .build(let keyState):
            formButton(keyState)
        case .followUp:
            PlaylistBuilderFollowUpField(
                text: $text,
                kind: .change,
                characterLimit: characterLimit,
                modelLabel: modelLabel,
                onSend: actions.send
            )
        case .request:
            PlaylistBuilderFollowUpField(
                text: $text,
                kind: .request,
                characterLimit: characterLimit,
                modelLabel: modelLabel,
                onSend: actions.send
            )
        }
    }

    private var isTextBlank: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var consentButtons: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 12) {
                Button(action: actions.allow) {
                    Text(PlaylistBuilderCopy.allow)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .accessibilityIdentifier("Playlist Builder Consent Allow")

                Button(action: actions.notNow) {
                    Text(PlaylistBuilderCopy.notNow)
                        .foregroundStyle(Color.primary)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("Playlist Builder Consent Not Now")
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var openSettingsButton: some View {
        Button(PlaylistBuilderCopy.openSettings, action: actions.openSettings)
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .accessibilityIdentifier("Playlist Builder Open Settings")
    }

    @ViewBuilder
    private func formButton(_ keyState: PlaylistBuilderKeyState?) -> some View {
        switch keyState {
        case nil:
            Button(PlaylistBuilderCopy.build, systemImage: "wand.and.sparkles", action: actions.send)
                .labelStyle(.titleAndIcon)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(isTextBlank)
                .accessibilityIdentifier("Playlist Builder Build")
                .padding()
        case .removed?:
            VStack(spacing: 0) {
                PlaylistBuilderKeyStateLine(state: .removed, provider: provider)
                openSettingsButton
                    .padding()
            }
        case let state?:
            VStack(spacing: 0) {
                PlaylistBuilderKeyStateLine(state: state, provider: provider)
                tryAgainButton(prominent: true, action: actions.send)
                    .disabled(isTextBlank)
                    .padding()
            }
        }
    }

    @ViewBuilder
    private func tryAgainButton(prominent: Bool, action: @escaping () -> Void) -> some View {
        let button = Button(PlaylistBuilderCopy.tryAgain, systemImage: "arrow.clockwise", action: action)
            .labelStyle(.titleAndIcon)
            .controlSize(.large)
            .accessibilityIdentifier("Playlist Builder Try Again")
        if prominent {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.glass)
        }
    }

    private func lineText(_ line: String) -> some View {
        Text(line)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 32)
            .padding(.top, 8)
    }
}
