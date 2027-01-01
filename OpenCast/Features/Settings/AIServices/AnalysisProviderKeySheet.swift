import OpenCastAnalysis
import OpenCastAnalysisProviders
import SwiftData
import SwiftUI

struct AnalysisProviderKeySheet: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL

    let provider: AnalysisProvider

    @State private var custom = CustomEndpointEditor()
    @State private var showsLiveTest = false
    @State private var draft = AnalysisKeyDraft()
    @State private var syncs = true
    @State private var test = AnalysisKeyTestState()
    @State private var testTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var isConfirmingRemove = false
    /// What the confirmation said, so Remove deletes exactly that: a synced copy that arrives
    /// while the dialog is open is not part of it.
    @State private var removalScope = AnalysisSyncedCopyStatus.absent
    @State private var isConfirmingSyncedCopyRemoval = false
    @State private var isConfirmingLocalSave = false
    @State private var isAskingAboutSkips = false
    @FocusState private var isEditingCustomFields: Bool
    @State private var customSaveTests = 0

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    if provider == .custom {
                        CustomEndpointFields(draft: $custom.draft)
                            .disabled(!custom.isLoaded)
                            .focused($isEditingCustomFields)
                        CustomEndpointTestSection(editor: custom, showsLiveTest: $showsLiveTest)
                        if let errorMessage {
                            Text(errorMessage)
                                .foregroundStyle(.red)
                        }
                        syncSection
                    } else {
                        keySection
                        syncSection
                        actionsSection
                    }
                    if presence.isSaved {
                        removeSection
                    }
                }
                .onChange(of: customSaveTests) {
                    revealCustomTest(in: proxy)
                }
            }
            .navigationTitle(provider.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showsLiveTest) {
                NavigationStack {
                    CustomEndpointLiveTestView(editor: custom)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showsLiveTest = false }
                            }
                        }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AIServicesCopy.cancel, action: cancel)
                        .accessibilityIdentifier("AI Services Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AIServicesCopy.save, action: requestSave)
                        .disabled(!canSave && !customSaveNeedsTest)
                        .accessibilityIdentifier("AI Services Save Key")
                        .confirmationDialog(
                            "Save here and remove the key from other devices?",
                            isPresented: $isConfirmingLocalSave,
                            titleVisibility: .visible
                        ) {
                            Button("Save on This Device Only", role: .destructive, action: save)
                            Button(AIServicesCopy.cancel, role: .cancel) {}
                        }
                        .confirmationDialog(
                            "Automatically skip ads with this model?",
                            isPresented: $isAskingAboutSkips,
                            titleVisibility: .visible
                        ) {
                            Button("Skip Ads Automatically", action: saveWithSkips)
                            Button("Show Markers Only", action: saveWithMarkersOnly)
                            Button(AIServicesCopy.cancel, role: .cancel) {}
                        } message: {
                            Text("opencast hasn’t tested this model, and models sometimes mistake parts of the show for ads. You can change this here later.")
                        }
                }
            }
        }
        .task {
            syncs = savedSyncs ?? (provider != .custom)
            if provider == .custom {
                custom.load(from: appModel.analysisKeys)
            }
        }
        .onChange(of: custom.draft.usesHTTP) { _, usesHTTP in
            if usesHTTP { syncs = false }
        }
        .interactiveDismissDisabled(custom.isTesting)
        .onDisappear(perform: discardDraft)
        .onChange(of: draft) { _, _ in
            invalidateTestResult()
        }
        .onChange(of: syncs) { _, _ in
            invalidateTestResult()
        }
    }

    // MARK: Sections

    private var keySection: some View {
        Section {
            SecureField(
                AIServicesCopy.keyFieldLabel(provider),
                text: $draft.text,
                prompt: Text(AIServicesCopy.fieldPrompt)
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityLabel(AIServicesCopy.keyFieldLabel(provider))
            .accessibilityIdentifier("AI Services Key Field")

            PasteButton(payloadType: String.self, onPaste: pasteKey)

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } header: {
            if provider == .google {
                Text(AIServicesCopy.googleKeyRequirement)
                    .textCase(nil)
                    .accessibilityIdentifier("AI Services Google Key Requirement")
            }
        } footer: {
            AnalysisKeyTestStatusLabel(
                provider: provider,
                isTesting: test.isTesting,
                result: test.result,
                isFreeTier: test.isFreeTier,
                showsImplausibleWarning: hasDraft && !isDraftPlausible
            )
        }
    }

    private var syncSection: some View {
        Section {
            Toggle(AIServicesCopy.syncToggle, isOn: $syncs)
                .disabled(custom.draft.usesHTTP)
                .accessibilityIdentifier("AI Services Sync Toggle")

            if appModel.analysisKeys.syncedCopyBesideLocalKey(for: provider) {
                Button(action: confirmSyncedCopyRemoval) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AIServicesCopy.removeSyncedCopy)
                        if provider != .custom {
                            Text(AIServicesCopy.syncedCopyAlsoElsewhere)
                                .font(.footnote)
                                .foregroundStyle(Color.secondary)
                        }
                    }
                }
                .accessibilityHint(AIServicesCopy.removeSyncedCopyHint)
                .accessibilityIdentifier("AI Services Remove Synced Copy")
                .confirmationDialog(
                    AIServicesCopy.removeSyncedCopyTitle,
                    isPresented: $isConfirmingSyncedCopyRemoval,
                    titleVisibility: .visible
                ) {
                    Button(AIServicesCopy.removeSyncedCopy, role: .destructive, action: removeSyncedCopy)
                    Button(AIServicesCopy.cancel, role: .cancel) {}
                } message: {
                    Text(AIServicesCopy.removeSyncedCopyMessage)
                }
            }
        } footer: {
            if provider != .custom {
                Text(AIServicesCopy.syncFooter)
            }
        }
    }

    private var actionsSection: some View {
        Section {
            Button(AIServicesCopy.test, systemImage: "checkmark.shield", action: testKey)
                .disabled(!canTest)
                .accessibilityHint(AIServicesCopy.testHint(provider))
                .accessibilityIdentifier("AI Services Test Key")

            if keyURL != nil {
                Button(AIServicesCopy.getKey(provider), systemImage: "arrow.up.forward.app", action: openKeyPage)
                    .accessibilityHint(AIServicesCopy.getKeyHint(provider))
                    .accessibilityIdentifier("AI Services Get Key")
            }
        }
    }

    private var removeSection: some View {
        Section {
            Button(AIServicesCopy.removeKey, systemImage: "trash", role: .destructive, action: confirmRemove)
                .accessibilityIdentifier("AI Services Remove Key")
                .confirmationDialog(
                    AIServicesCopy.removeTitle(provider),
                    isPresented: $isConfirmingRemove,
                    titleVisibility: .visible
                ) {
                    Button(AIServicesCopy.removeKey, role: .destructive, action: remove)
                    Button(AIServicesCopy.cancel, role: .cancel) {}
                } message: {
                    Text(AIServicesCopy.removeMessage(syncedCopy: removalScope))
                }
        }
    }

    // MARK: State

    private var presence: AnalysisKeyPresence {
        appModel.analysisKeys.presence(for: provider)
    }

    private var savedSyncs: Bool? {
        if case .saved(let synced) = presence {
            synced
        } else {
            nil
        }
    }

    private var keyURL: URL? {
        appModel.analysisPolicy.snapshot.bundle.providers[provider]?.keyURL
    }

    private var hasDraft: Bool {
        draft.text.contains { !$0.isWhitespace }
    }

    private var isDraftPlausible: Bool {
        AnalysisProviderKeyFormat.isPlausible(draft.text)
    }

    private var canSave: Bool {
        if provider == .custom {
            return custom.canSave(
                syncChanged: savedSyncs != syncs,
                needsTest: appModel.analysisKeys.customEndpointNeedsTest
            )
        }
        if hasDraft {
            return isDraftPlausible
        }
        guard let savedSyncs else {
            return false
        }
        return syncs != savedSyncs
    }

    private var customSaveNeedsTest: Bool {
        provider == .custom && custom.savesAfterTest(
            syncChanged: savedSyncs != syncs,
            needsTest: appModel.analysisKeys.customEndpointNeedsTest
        )
    }

    private var testSubject: AnalysisKeyTestSubject {
        AnalysisKeyTestSubject.choose(draft: draft.text, hasSavedKey: presence.isSaved)
    }

    private var canTest: Bool {
        !test.isTesting && testSubject != .none
    }

    private var actions: AnalysisKeySheetActions {
        AnalysisKeySheetActions(
            provider: provider,
            keys: appModel.analysisKeys,
            tier: appModel.analysisKeyTier,
            modelContext: modelContext
        )
    }

    // MARK: Actions

    private func pasteKey(_ pastedStrings: [String]) {
        guard let pasted = pastedStrings.first else {
            return
        }
        draft.text = pasted
    }

    private func testKey() {
        errorMessage = nil
        invalidateTestResult()
        let key: AnalysisProviderKey?
        switch testSubject {
        case .typed:
            key = AnalysisProviderKey(draft.text)
        case .saved:
            key = try? appModel.analysisKeys.key(for: provider)
        case .none:
            return
        }
        guard let generation = test.start(key: key), let key else {
            return
        }

        let tester = appModel.analysisKeyTester
        let snapshot = appModel.analysisPolicy.snapshot
        let provider = provider
        let isSavedKey = testSubject == .saved
        let actions = actions
        testTask = Task {
            let result = await tester.test(key, provider: provider, snapshot: snapshot)
            // Only a key Google accepted can be asked about its tier.
            let tier: AnalysisTierCheckResult = if provider == .google, result == .accepted {
                await tester.checkTier(key, snapshot: snapshot)
            } else {
                .inconclusive
            }
            guard !Task.isCancelled else {
                return
            }
            let answer = AnalysisKeyTierStore.Answer(result: tier, keyDigest: key.digest, answeredAt: .now)
            guard test.finish(result, tier: answer, generation: generation) else {
                return
            }
            // A typed key's answer waits for Save, which keeps it only if
            // that same key is what ends up saved.
            if isSavedKey {
                actions.applyTierAnswer(answer)
            }
            testTask = nil
        }
    }

    private func cancel() {
        custom.cancelTest()
        dismiss()
    }

    private func requestSave() {
        if customSaveNeedsTest {
            isEditingCustomFields = false
            customSaveTests += 1
            custom.test(using: appModel, then: requestSave)
        } else if provider == .custom, custom.asksAboutSkips {
            isAskingAboutSkips = true
        } else {
            confirmSave()
        }
    }

    private func saveWithSkips() {
        custom.answerSkips(true)
        confirmSave()
    }

    private func saveWithMarkersOnly() {
        custom.answerSkips(false)
        confirmSave()
    }

    private func confirmSave() {
        if provider == .custom, savedSyncs == true, !syncs {
            isConfirmingLocalSave = true
        } else {
            save()
        }
    }

    private func save() {
        errorMessage = nil
        if provider == .custom {
            if canSave, custom.save(to: appModel.analysisKeys, syncs: syncs) {
                dismiss()
            }
            return
        }
        let tested = test.tier
        invalidateTestResult()
        if hasDraft {
            guard isDraftPlausible, let key = AnalysisProviderKey(draft.text) else {
                return
            }
            do throws(AnalysisProviderKeyStoreError) {
                try actions.save(key, syncs: syncs, tested: tested)
            } catch {
                showSaveFailure(error)
                return
            }
        } else if let savedSyncs, syncs != savedSyncs {
            do throws(AnalysisProviderKeyStoreError) {
                try actions.setSyncs(syncs, tested: tested)
            } catch {
                showSaveFailure(error)
                return
            }
        } else {
            return
        }
        draft = AnalysisKeyDraft()
        dismiss()
    }

    /// A sync-off save that wrote the key but failed to delete the synced copy did save it here,
    /// so the typed key goes; any other failure keeps it.
    private func showSaveFailure(_ error: AnalysisProviderKeyStoreError) {
        if error.savedLocallyLeavingSyncedCopy(syncs: syncs) {
            errorMessage = AIServicesCopy.syncOffIncomplete
            draft = AnalysisKeyDraft()
        } else {
            errorMessage = AIServicesCopy.saveFailed
        }
    }

    private func revealCustomTest(in proxy: ScrollViewProxy) {
        withAnimation {
            proxy.scrollTo(CustomEndpointTestSection.bottomRowID)
        }
    }

    private func confirmSyncedCopyRemoval() {
        isConfirmingSyncedCopyRemoval = true
    }

    private func removeSyncedCopy() {
        errorMessage = nil
        do {
            try appModel.analysisKeys.removeSyncedCopy(provider: provider)
        } catch {
            errorMessage = AIServicesCopy.syncedCopyRemovalFailed
        }
    }

    private func confirmRemove() {
        removalScope = appModel.analysisKeys.removalScope(for: provider)
        isConfirmingRemove = true
    }

    private func remove() {
        errorMessage = nil
        invalidateTestResult()
        do {
            try actions.remove(includingSyncedCopy: removalScope != .absent)
        } catch {
            errorMessage = AIServicesCopy.removeFailed
            return
        }
        appModel.cancelAnalysisRuns(onProvider: provider)
        draft = AnalysisKeyDraft()
        dismiss()
    }

    private func openKeyPage() {
        guard let keyURL else {
            return
        }
        openURL(keyURL)
    }

    private func invalidateTestResult() {
        testTask?.cancel()
        testTask = nil
        test.invalidate()
    }

    private func discardDraft() {
        custom.discard()
        invalidateTestResult()
        draft = AnalysisKeyDraft()
    }
}

#Preview("New Key") {
    Text("AI Services")
        .sheet(isPresented: .constant(true)) {
            AnalysisProviderKeySheet(provider: .google)
        }
        .environment(AIServicesPreviewSamples.appModel())
        .preferredColorScheme(.dark)
}

#Preview("Saved Key") {
    @Previewable @State var appModel = AIServicesPreviewSamples.appModel(savedProviders: [.openai: false])

    Text("AI Services")
        .sheet(isPresented: .constant(true)) {
            AnalysisProviderKeySheet(provider: .openai)
        }
        .environment(appModel)
        .task {
            await appModel.analysisKeys.refreshPresences()
        }
        .preferredColorScheme(.light)
}
