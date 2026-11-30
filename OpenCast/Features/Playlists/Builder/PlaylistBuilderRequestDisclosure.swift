import OpenCastAnalysis
import SwiftUI

struct PlaylistBuilderRequestDisclosure: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @State private var sheetDestination: SheetDestination?

    let provider: AnalysisProvider

    // Never registered: `openLink` takes it before the system URL router sees it.
    private static let learnMoreURL = URL(string: "opencast-help://\(HelpTopicID.playlistBuilder)")

    var body: some View {
        Text(line)
            .environment(\.openURL, OpenURLAction(handler: openLink))
            .sheet(item: $sheetDestination) { destination in
                // Sheets inherit the presenting view's environment, and Section
                // footers style their content footnote/secondary.
                SheetDestinationView(destination: destination, onDismiss: closeTopic)
                    .environment(appModel)
                    .font(.body)
                    .foregroundStyle(Color.primary)
            }
    }

    private var line: AttributedString {
        var learnMore = AttributedString(PlaylistBuilderCopy.learnMore)
        learnMore.link = Self.learnMoreURL
        return AttributedString("\(PlaylistBuilderCopy.requestDisclosure(provider)) ") + learnMore
    }

    private func openLink(_ url: URL) -> OpenURLAction.Result {
        guard url == Self.learnMoreURL else {
            return .systemAction
        }
        sheetDestination = .helpTopic(id: HelpTopicID.playlistBuilder)
        return .handled
    }

    private func closeTopic() {
        sheetDestination = nil
    }
}
