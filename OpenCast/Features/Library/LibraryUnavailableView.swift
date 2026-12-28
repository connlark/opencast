import SwiftData
import SwiftUI

struct LibraryUnavailableView: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext

    let title: String
    let message: String

    var body: some View {
        let library = appModel.library
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(library.libraryRecoveryError ?? message)
        } actions: {
            if library.isRebuildingLibrary {
                ProgressView("Rebuilding from feeds…")
            } else if library.isRetryingLibrary {
                ProgressView("Opening episode list…")
            } else if library.initialLoadFailure != nil {
                Button("Retry") {
                    Task { await library.retryLibrary(modelContext: modelContext) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier(title)
    }
}
