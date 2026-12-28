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
        } header: {
            Text("OpenAI-compatible server")
        } footer: {
            if draft.usesHTTP {
                Label(AIServicesCopy.httpDisclosure, systemImage: "exclamationmark.triangle")
            } else if draft.isOpenRouter {
                Text("Limiting data collection can leave a model with no available provider.")
            } else {
                Text("Include the API prefix, such as /v1. Changing the address clears your key and header values.")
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
                Text("None").tag("none")
                Text("Low").tag("low")
                Text("Medium").tag("medium")
                Text("High").tag("high")
            }
        } footer: {
            Text("Untested model. Test checks the connection and response format. It can’t tell how accurately the model finds ads.")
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
        } footer: {
            if !draft.headers.isEmpty {
                Text("Use {run_id} in a value to send the same ID for every request in one analysis. Swipe left to delete a header.")
            }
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
