import SwiftUI

struct CustomEndpointTestSection: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Bindable var editor: CustomEndpointEditor

    var body: some View {
        Section {
            Text(AIServicesCopy.customDisclosure)
                .font(.subheadline)
                .foregroundStyle(.secondary)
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
            Button(AIServicesCopy.test, systemImage: "checkmark.shield", action: test)
                .disabled(!editor.canTest)
                .accessibilityIdentifier("AI Services Test Key")
        } footer: {
            Text("Test before saving a new or changed endpoint on each device.")
        }
        Section {
            Toggle("Automatically Skip Ads", isOn: $editor.autoSkip)
                .disabled(!editor.canChangeSkips(needsTest: appModel.analysisKeys.customEndpointNeedsTest))
                .accessibilityIdentifier("Custom Endpoint Automatic Skips")
        } footer: {
            Text("This untested model may skip parts of the show by mistake. Turning this on includes saved results for this setup on this device. Changing the endpoint or model turns it off.")
        }
    }

    private func test() {
        editor.test(using: appModel)
    }
}
