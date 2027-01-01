import SwiftUI

struct CustomEndpointTestSection: View {
    static let bottomRowID = "custom-endpoint-test-bottom-row"

    @Environment(OpenCastAppModel.self) private var appModel
    @Bindable var editor: CustomEndpointEditor
    @Binding var showsLiveTest: Bool

    var body: some View {
        let needsTest = appModel.analysisKeys.customEndpointNeedsTest
        Section {
            Button("Test Connection", systemImage: "checkmark.shield", action: test)
                .disabled(!editor.canTest)
                .accessibilityIdentifier("AI Services Test Key")
            AnalysisKeyTestStatusLabel(
                provider: .custom,
                isTesting: editor.isTesting,
                result: editor.result,
                showsImplausibleWarning: false
            )
            if let message = editor.message {
                Text(message)
                    .foregroundStyle(.red)
            }
            Button("Live Test", systemImage: "waveform", action: showLiveTest)
                .disabled(!editor.canRunLiveTest(needsTest: needsTest))
                .accessibilityIdentifier("Custom Endpoint Live Test")
                .id(Self.bottomRowID)
        }
        Section {
            Toggle("Automatically Skip Ads", isOn: $editor.autoSkip)
                .tint(.red)
                .disabled(!editor.canChangeSkips(needsTest: needsTest))
                .accessibilityIdentifier("Custom Endpoint Automatic Skips")
        }
    }

    private func test() {
        editor.test(using: appModel)
    }

    private func showLiveTest() {
        showsLiveTest = true
    }
}
