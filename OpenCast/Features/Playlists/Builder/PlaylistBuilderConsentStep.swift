import OpenCastAnalysis
import SwiftUI

struct PlaylistBuilderConsentStep: View {
    let provider: AnalysisProvider
    let errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text(PlaylistBuilderCopy.consentTitle(provider))
                    .font(.title2)
                    .bold()
                    .accessibilityAddTraits(.isHeader)

                PlaylistBuilderConsentPoint(systemImage: "paperplane") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(PlaylistBuilderCopy.consentWhatIsSent(provider))
                        PlaylistBuilderConsentChips()
                    }
                }
                PlaylistBuilderConsentPoint(systemImage: "iphone") {
                    Text(PlaylistBuilderCopy.consentWhereItGoes(provider))
                }
                PlaylistBuilderConsentPoint(systemImage: "eye.slash") {
                    Text(PlaylistBuilderCopy.consentNeverSent)
                }
                PlaylistBuilderConsentPoint(systemImage: "gearshape") {
                    Text(PlaylistBuilderCopy.consentTurnOff)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}
