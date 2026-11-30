#if DEBUG
import SwiftUI

/// Stands in for the app's root view, so none of its startup work runs beside the evaluation.
struct PlaylistBuilderEvaluationRootView: View {
    var body: some View {
        Text("Playlist builder evaluation")
            .task {
                await PlaylistBuilderEvaluationRunner.runIfRequested()
            }
    }
}
#endif
