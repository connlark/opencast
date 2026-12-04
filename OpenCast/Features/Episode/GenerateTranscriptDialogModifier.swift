import SwiftUI

struct GenerateTranscriptDialogModifier: ViewModifier {
    @Environment(OpenCastAppModel.self) private var appModel

    @Bindable var gate: GenerateTranscriptGate

    func body(content: Content) -> some View {
        content.confirmationDialog(
            gate.pending?.question.title ?? "",
            isPresented: $gate.isAsking,
            titleVisibility: .visible,
            presenting: gate.pending
        ) { pending in
            if pending.question.offersDownload {
                Button("Download Model") {
                    gate.answer(.downloadModel, to: pending, appModel: appModel)
                }
            }
            Button("Transcribe Without It") {
                gate.answer(.transcribeWithoutIt, to: pending, appModel: appModel)
            }
            Button("Cancel", role: .cancel) {
                gate.answer(.cancel, to: pending, appModel: appModel)
            }
        } message: { pending in
            Text(pending.question.message)
        }
    }
}

extension View {
    func generateTranscriptDialog(gate: GenerateTranscriptGate) -> some View {
        modifier(GenerateTranscriptDialogModifier(gate: gate))
    }
}
