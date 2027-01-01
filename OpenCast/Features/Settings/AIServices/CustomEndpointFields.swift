import OpenCastAnalysisProviders
import SwiftUI

struct CustomEndpointFields: View {
    @Binding var draft: CustomEndpointDraft

    var body: some View {
        Section {
            TextField("Base URL", text: $draft.baseURL)
                .keyboardType(.URL)
                .accessibilityIdentifier("AI Services Base URL")
            if draft.isOpenRouter {
                Toggle("Deny provider data collection", isOn: $draft.denyDataCollection)
            } else {
                Button("Use OpenRouter", action: useOpenRouter)
            }
            if draft.usesHTTP {
                Label("Unencrypted HTTP", systemImage: "lock.open")
                    .foregroundStyle(.orange)
            }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()

        Section {
            TextField("Model name", text: $draft.model)
                .accessibilityIdentifier("AI Services Model")
            SecureField(draft.canReuseSavedKey ? "Replace saved key" : "API key", text: $draft.key.text)
                .accessibilityIdentifier("AI Services Key Field")
            PasteButton(payloadType: String.self, onPaste: pasteKey)
            Picker("Thinking", selection: $draft.thinking) {
                ForEach(CustomEndpointDraft.thinkingLevels, id: \.value) { level in
                    Text(level.title).tag(level.value)
                }
            }
            SettingsExternalLinkRow(title: "Model Discussion", destination: OpenCastConstants.modelDiscussionURL)
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()

        Section {
            ForEach($draft.headers) { $header in
                VStack(alignment: .leading) {
                    TextField("Header name", text: $header.name)
                    SecureField("Header value", text: $header.value.text)
                }
            }
            .onDelete(perform: removeHeaders)
            Button("Add Header", systemImage: "plus", action: addHeader)
                .disabled(draft.headers.count >= 8)
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }

    private func useOpenRouter() {
        draft.baseURL = CustomAnalysisEndpoint.openRouterBaseURL
    }

    private func pasteKey(_ strings: [String]) {
        if let value = strings.first {
            draft.key.text = value
        }
    }

    private func addHeader() {
        draft.headers.append(.init())
    }

    private func removeHeaders(_ offsets: IndexSet) {
        draft.headers.remove(atOffsets: offsets)
    }
}
