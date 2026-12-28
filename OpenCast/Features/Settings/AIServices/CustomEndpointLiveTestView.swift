import OpenCastAnalysisProviders
import SwiftUI

struct CustomEndpointLiveTestView: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Bindable var editor: CustomEndpointEditor

    var body: some View {
        Form {
            Section {
                LabeledContent("Model", value: editor.draft.model)
                LabeledContent("Thinking") {
                    Text(editor.liveTestThinking)
                }
                Picker("Sample", selection: $editor.sample) {
                    ForEach(CustomEndpointSample.allCases, id: \.self) { sample in
                        Text(sample.title).tag(sample)
                    }
                }
                .disabled(editor.isRunningLiveTest)
                if editor.isRunningLiveTest {
                    HStack {
                        ProgressView()
                        Text("Analyzing sample…")
                        Spacer()
                        Button("Stop", role: .cancel, action: editor.cancelLiveTest)
                    }
                } else {
                    Button(editor.liveResult == nil ? "Run Live Test" : "Run Again", systemImage: "play.fill", action: run)
                        .disabled(!editor.canRunLiveTest(needsTest: appModel.analysisKeys.customEndpointNeedsTest))
                        .accessibilityIdentifier("Run Live Test")
                }
                if let message = editor.message {
                    Text(message)
                        .foregroundStyle(.red)
                }
            } footer: {
                let host = editor.draft.address?.host() ?? "your server"
                switch editor.sample {
                case .orbitReport:
                    Text("Sends the 5-minute synthetic transcript to \(host) for ad detection, chapters and a summary. Charges may apply.")
                case .deepDiveAI:
                    Text("Sends the sample transcript to \(host) for ad detection, chapters and a summary. Charges may apply.")
                }
            }

            switch editor.liveResult {
            case .adsFailed(let failure):
                Section("Ad detection") { failureLabel(failure) }
            case .chaptersFailed(_, let failure):
                Section("Chapters & Summary") { failureLabel(failure) }
            case .success, nil:
                EmptyView()
            }
            CustomEndpointSampleBreaks(sample: editor.sample, result: editor.liveResult)
            if case .success(_, let chapters, let summary) = editor.liveResult {
                Section("Chapters") {
                    ForEach(chapters) { chapter in
                        HStack(alignment: .firstTextBaseline) {
                            Text(EpisodeChaptersCard.startTimeText(chapter.startTime))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            Text(chapter.title)
                        }
                    }
                }
                Section("Summary") {
                    if let summary {
                        Text(summary)
                    } else {
                        Text("No summary returned")
                    }
                }
            }
        }
        .navigationTitle("Live Test")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear(perform: editor.cancelLiveTest)
    }

    private func run() {
        editor.runLiveTest(using: appModel)
    }

    private func failureLabel(_ failure: AnalysisProviderFailure) -> some View {
        Label(AIServicesCopy.testResult(.failed(failure), provider: .custom), systemImage: "exclamationmark.triangle")
    }
}
