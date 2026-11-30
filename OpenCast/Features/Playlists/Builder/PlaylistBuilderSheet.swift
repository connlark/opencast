import OpenCastAnalysis
import SwiftData
import SwiftUI

struct PlaylistBuilderSheet: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let onOpenPlaylist: (String) -> Void
    let onOpenSettings: () -> Void

    @State private var session: PlaylistBuilderSession?
    @State private var hasAppeared = false
    @State private var isKeyRemoved = false
    @State private var text = ""
    @State private var awaitsRequestEnd = false
    @State private var answeredNotNow = false
    @State private var shownProvider: AnalysisProvider?
    @State private var shownModelLabel: String?
    @State private var shownCharacterLimit = 0
    @State private var namedShowIDs: [PlaylistBuilderSessionDraft.ID: [String]] = [:]
    @State private var newSessionTask: Task<Void, Never>?
    @State private var consentErrorMessage: String?
    @State private var isConfirmingCancel = false
    @State private var actionAfterDiscard: (() -> Void)?
    @State private var discardDraftCount = 1
    @State private var saveErrorMessage: String?

    var body: some View {
        let sections = currentSections
        let surface = self.surface(of: sections)
        NavigationStack {
            content(surface, sections: sections)
                .navigationTitle(PlaylistBuilderCopy.sheetTitle)
                .navigationSubtitle(displayedProvider.map(PlaylistBuilderCopy.subtitle) ?? "")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    toolbarContent
                }
                .safeAreaBar(edge: .bottom) {
                    bottomBar(surface, sections: sections)
                }
                .alert(
                    PlaylistBuilderCopy.discardTitle(draftCount: discardDraftCount),
                    item: $actionAfterDiscard
                ) { action in
                    Button(PlaylistBuilderCopy.discard, role: .destructive, action: action)
                    Button(PlaylistBuilderCopy.keepEditing, role: .cancel) {}
                }
        }
        .interactiveDismissDisabled(hasDrafts)
        // A run keeps its session sending until `close()`. On the stack, not its
        // content, which a push inside the sheet would also make disappear.
        .onAppear(perform: openSession)
        .onDisappear(perform: closeSession)
        .onChange(of: surface == .gone, dismissIfGone)
        .onChange(of: awaitsRequestEnd && session?.activity == .idle, requestEnded)
        .onChange(of: session?.drafts.map(\.id) ?? [], noteArrivedDrafts)
        .alert(PlaylistOrganizerCopy.saveErrorTitle, item: $saveErrorMessage) { _ in
        } message: { message in
            Text(message)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(PlaylistBuilderCopy.cancel, action: cancel)
                .confirmationDialog(
                    PlaylistBuilderCopy.discardTitle(draftCount: discardDraftCount),
                    isPresented: $isConfirmingCancel,
                    titleVisibility: .visible
                ) {
                    Button(PlaylistBuilderCopy.discard, role: .destructive, action: dismiss.callAsFunction)
                    Button(PlaylistBuilderCopy.keepEditing, role: .cancel) {}
                }
        }
        if let session, session.drafts.count == 1, let draft = session.drafts.first {
            ToolbarItem(placement: .confirmationAction) {
                Button(Self.saveTitle(for: draft), systemImage: "checkmark", role: .confirm, action: saveOnlyDraft)
                    .disabled(!session.canSave(draft.id) || session.activity != .idle)
                    .accessibilityIdentifier("Playlist Builder Save")
            }
        }
    }

    @ViewBuilder
    private func content(_ surface: PlaylistBuilderSurface?, sections: [PlaylistBuilderSection]) -> some View {
        if let surface, let provider = displayedProvider {
            switch surface {
            case .gone:
                Color.clear
            case .consent:
                PlaylistBuilderConsentStep(provider: provider, errorMessage: consentErrorMessage)
            case .column:
                if let session {
                    PlaylistBuilderColumn(
                        session: session,
                        sections: sections.filter { $0.isDrawn },
                        namedShowIDs: namedShowIDs,
                        onSave: save
                    )
                    .id(ObjectIdentifier(session))
                }
            case .form(let keyState):
                PlaylistBuilderRequestForm(
                    text: $text,
                    characterLimit: characterLimit,
                    provider: provider,
                    modelLabel: displayedModelLabel,
                    keyState: keyState
                )
            }
        } else {
            Color.clear
        }
    }

    /// Never `EmptyView`: an empty bottom inset pushes centred content to the top.
    @ViewBuilder
    private func bottomBar(_ surface: PlaylistBuilderSurface?, sections: [PlaylistBuilderSection]) -> some View {
        if let surface, let provider = displayedProvider {
            PlaylistBuilderBottomBar(
                bottom: bottom(on: surface, sections: sections),
                text: $text,
                characterLimit: characterLimit,
                provider: provider,
                modelLabel: displayedModelLabel ?? "",
                actions: bottomActions
            )
        } else {
            Color.clear
                .frame(height: 0)
        }
    }

    // MARK: - What it shows

    private var currentSections: [PlaylistBuilderSection] {
        guard let session else {
            return []
        }
        return PlaylistBuilderSection.all(requests: session.requests, steps: session.steps)
    }

    /// `nil` until the sheet has appeared: before that it holds no session, which reads as gone.
    private func surface(of sections: [PlaylistBuilderSection]) -> PlaylistBuilderSurface? {
        guard hasAppeared else {
            return nil
        }
        return PlaylistBuilderSurface(
            holdsSession: session != nil,
            isKeyRemoved: isKeyRemoved,
            ending: session?.ending,
            endOfConversation: session?.endOfConversation,
            isConsentGranted: isProviderGranted,
            answeredNotNow: answeredNotNow,
            drawsSection: sections.contains { $0.isDrawn }
        )
    }

    private func bottom(on surface: PlaylistBuilderSurface, sections: [PlaylistBuilderSection]) -> PlaylistBuilderBottom {
        PlaylistBuilderBottom(
            surface: surface,
            activity: session?.activity ?? .idle,
            ending: session?.ending,
            endOfConversation: session?.endOfConversation,
            keyChange: session?.keyChange,
            canContinue: session?.canContinue ?? false,
            lastSectionMadeDraft: sections.last?.madeDraft ?? false,
            hasDrafts: hasDrafts
        )
    }

    private var bottomActions: PlaylistBuilderBottomActions {
        PlaylistBuilderBottomActions(
            allow: allow,
            notNow: notNow,
            stop: stopRequest,
            openSettings: openSettings,
            tryAgainOnNewSession: tryAgainOnNewSession,
            newRequest: newRequest,
            tryAgain: continueRequest,
            send: sendField
        )
    }

    private var isProviderGranted: Bool {
        guard let provider = session?.provider else {
            return false
        }
        return appModel.playlistBuilderConsent.isGranted(provider)
    }

    private var displayedProvider: AnalysisProvider? {
        session?.provider ?? shownProvider
    }

    private var displayedModelLabel: String? {
        session?.modelLabel ?? shownModelLabel
    }

    private var characterLimit: Int {
        session?.requestCharacterLimit ?? shownCharacterLimit
    }

    private var hasDrafts: Bool {
        !(session?.drafts.isEmpty ?? true)
    }

    private static func saveTitle(for draft: PlaylistBuilderSessionDraft) -> String {
        switch draft.content {
        case .manual:
            PlaylistBuilderCopy.savePlaylist
        case .smart:
            PlaylistBuilderCopy.saveSmartPlaylist
        }
    }

    // MARK: - Its life

    private func openSession() {
        guard !hasAppeared else {
            return
        }
        hasAppeared = true
        guard appModel.isPlaylistBuilderEligible else {
            return
        }
        let session = appModel.makePlaylistBuilderSession()
        session.prepare(modelContext: modelContext)
        self.session = session
    }

    private func closeSession() {
        newSessionTask?.cancel()
        newSessionTask = nil
        session?.close()
    }

    private func dismissIfGone(_ wasGone: Bool, _ isGone: Bool) {
        if isGone {
            dismiss()
        }
    }

    /// Read from the sheet's own mark, not from activity leaving idle: a key check can end
    /// before any update shows it running.
    private func requestEnded(_ wasEnded: Bool, _ isEnded: Bool) {
        guard isEnded, let session else {
            return
        }
        awaitsRequestEnd = false
        returnRequestToField(from: session)
    }

    private func returnRequestToField(from session: PlaylistBuilderSession) {
        guard let last = PlaylistBuilderSection.all(requests: session.requests, steps: session.steps).last else {
            return
        }
        let failureReturnsIt = if case .failed(let failure)? = last.ending { failure.returnsRequestToField } else { false }
        text = !last.isDrawn || session.drafts.isEmpty || failureReturnsIt ? last.text : ""
    }

    private func noteArrivedDrafts(_ old: [PlaylistBuilderSessionDraft.ID], _ new: [PlaylistBuilderSessionDraft.ID]) {
        guard let session else {
            return
        }
        for draft in session.drafts where !old.contains(draft.id) {
            if case .smart(let rule, let namedShows, _) = draft.content {
                namedShowIDs[draft.id] = namedShows ? (rule.podcastIDs ?? []) : []
            }
            AccessibilityNotification.Announcement(PlaylistBuilderCopy.draftReadyAnnouncement(draft.name)).post()
        }
    }

    // MARK: - Actions

    private func cancel() {
        guard let session, !session.drafts.isEmpty else {
            dismiss()
            return
        }
        discardDraftCount = session.drafts.count
        isConfirmingCancel = true
    }

    private func allow() {
        guard let session, let provider = session.provider else {
            return
        }
        let consent = appModel.playlistBuilderConsent
        session.grantConsent(modelContext: modelContext)
        guard consent.isGranted(provider) else {
            consentErrorMessage = consent.lastErrorMessage
            return
        }
        consentErrorMessage = nil
        if session.ending == .providerChanged {
            return
        }
        if session.canContinue {
            continueRequest()
        } else if let last = session.requests.last, last.ending == .consentRequired {
            send(last.text, in: session)
        }
    }

    private func notNow() {
        guard let session,
              PlaylistBuilderSection.all(requests: session.requests, steps: session.steps).contains(where: { $0.isDrawn })
        else {
            dismiss()
            return
        }
        answeredNotNow = true
    }

    private func stopRequest() {
        session?.stop()
    }

    private func continueRequest() {
        guard let session else {
            return
        }
        answeredNotNow = false
        session.continueRequest(modelContext: modelContext)
        awaitsRequestEnd = session.activity != .idle
    }

    private func sendField() {
        guard let session else {
            return
        }
        send(text, in: session)
    }

    private func send(_ request: String, in session: PlaylistBuilderSession) {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard session.activity == .idle, session.endOfConversation == nil, !request.isEmpty else {
            return
        }
        answeredNotNow = false
        consentErrorMessage = nil
        text = ""
        session.send(request, modelContext: modelContext)
        // A request refused before its run started has already ended.
        if session.activity == .idle {
            returnRequestToField(from: session)
        } else {
            awaitsRequestEnd = true
        }
    }

    private func openSettings() {
        discardDraftsFirst(then: onOpenSettings)
    }

    private func newRequest() {
        discardDraftsFirst(then: startNewRequest)
    }

    private func tryAgainOnNewSession() {
        discardDraftsFirst(then: startTryAgainOnNewSession)
    }

    private func discardDraftsFirst(then action: @escaping () -> Void) {
        guard let session, !session.drafts.isEmpty else {
            action()
            return
        }
        discardDraftCount = session.drafts.count
        actionAfterDiscard = action
    }

    private func startNewRequest() {
        replaceSession(sendingAtOnce: false)
    }

    private func startTryAgainOnNewSession() {
        replaceSession(sendingAtOnce: true)
    }

    private func replaceSession(sendingAtOnce: Bool) {
        guard newSessionTask == nil, let started = session else {
            return
        }
        let draftStood = !started.drafts.isEmpty
        let carried = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? started.requests.last?.text ?? ""
            : text
        newSessionTask = Task {
            await appModel.analysisKeys.refreshPresences()
            // By now the sheet may be gone, or hold another session.
            guard !Task.isCancelled else {
                return
            }
            newSessionTask = nil
            guard session === started else {
                return
            }
            beginSession(
                replacing: started,
                fieldText: sendingAtOnce || !draftStood ? carried : "",
                sendsIfUnchanged: sendingAtOnce && !draftStood
            )
        }
    }

    /// The new session is stored before anything is sent on it, so the session the stack's
    /// onDisappear closes is always the one that could send.
    private func beginSession(replacing started: PlaylistBuilderSession, fieldText: String, sendsIfUnchanged: Bool) {
        let showing = started.provider ?? shownProvider
        let showingModelID = started.modelID
        shownProvider = showing
        shownModelLabel = started.modelLabel ?? shownModelLabel
        shownCharacterLimit = started.requestCharacterLimit
        started.close()
        answeredNotNow = false
        consentErrorMessage = nil
        namedShowIDs = [:]
        text = fieldText
        guard appModel.isPlaylistBuilderEligible else {
            session = nil
            isKeyRemoved = !appModel.hasPlaylistBuilderKey
            return
        }
        let next = appModel.makePlaylistBuilderSession()
        session = next
        next.prepare(modelContext: modelContext)
        if sendsIfUnchanged, next.provider == showing, next.modelID == showingModelID {
            send(fieldText, in: next)
        }
    }

    private func saveOnlyDraft() {
        guard let draft = session?.drafts.first else {
            return
        }
        save(draft.id)
    }

    private func save(_ id: PlaylistBuilderSessionDraft.ID) {
        guard let session, session.activity == .idle, session.canSave(id) else {
            return
        }
        guard let playlistID = session.save(id, modelContext: modelContext) else {
            saveErrorMessage = session.saveErrorMessage
            return
        }
        if session.drafts.isEmpty {
            onOpenPlaylist(playlistID)
        }
    }
}
