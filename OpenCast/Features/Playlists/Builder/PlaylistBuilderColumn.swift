import SwiftUI

struct PlaylistBuilderColumn: View {
    let session: PlaylistBuilderSession
    let sections: [PlaylistBuilderSection]
    let namedShowIDs: [PlaylistBuilderSessionDraft.ID: [String]]
    let onSave: (PlaylistBuilderSessionDraft.ID) -> Void

    @State private var editingDraftID: PlaylistBuilderSessionDraft.ID?

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(sections) { section in
                    Section {
                        PlaylistBuilderRequestBubble(text: section.text)
                            .id(Self.requestRowID(section.id))
                    }
                    // A section of its own, so the rounded edges the List clips a section's rows to
                    // are the card's own.
                    if section.card != .none {
                        Section {
                            card(for: section)
                                .id(Self.cardRowID(section.id))
                        }
                    }
                    ForEach(drafts(madeIn: section)) { draft in
                        draftSection(draft)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
            .scrollDismissesKeyboard(.interactively)
            .environment(\.editMode, .constant(isEditingDraft ? .active : .inactive))
            .onChange(of: sections.last) { _, last in
                keepLatestInView(last, with: proxy)
            }
        }
    }

    private var modelLabel: String {
        session.modelLabel ?? ""
    }

    private var isEditingDraft: Bool {
        guard let editingDraftID else {
            return false
        }
        return session.drafts.contains { $0.id == editingDraftID }
    }

    private func drafts(madeIn section: PlaylistBuilderSection) -> [PlaylistBuilderSessionDraft] {
        session.drafts.filter { section.requestIDs.contains($0.requestID) }
    }

    @ViewBuilder
    private func card(for section: PlaylistBuilderSection) -> some View {
        if let outcome = outcome(of: section) {
            stepCard(for: section) {
                PlaylistBuilderOutcomeBlock(outcome: outcome)
            }
        } else {
            stepCard(for: section) {
                EmptyView()
            }
        }
    }

    private func stepCard<Block: View>(
        for section: PlaylistBuilderSection,
        @ViewBuilder block: () -> Block
    ) -> some View {
        PlaylistBuilderStepCard(
            section: section,
            today: session.today,
            activity: session.activity,
            waitingSince: session.waitingSince,
            modelLabel: modelLabel,
            block: block
        )
    }

    private func outcome(of section: PlaylistBuilderSection) -> PlaylistBuilderSectionOutcome? {
        guard let provider = session.provider else {
            return nil
        }
        return PlaylistBuilderSectionOutcome(
            section: section,
            keyChange: session.keyChange,
            provider: provider,
            modelLabel: modelLabel
        )
    }

    @ViewBuilder
    private func draftSection(_ draft: PlaylistBuilderSessionDraft) -> some View {
        switch draft.content {
        case .manual:
            PlaylistBuilderManualDraftSection(
                session: session,
                draft: draft,
                editingDraftID: $editingDraftID,
                onSave: ownSave(for: draft.id)
            )
        case .smart:
            PlaylistBuilderSmartDraftSection(
                session: session,
                draft: draft,
                namedShowIDs: namedShowIDs[draft.id] ?? [],
                onSave: ownSave(for: draft.id)
            )
        }
    }

    private func ownSave(for id: PlaylistBuilderSessionDraft.ID) -> (() -> Void)? {
        guard session.drafts.count > 1 else {
            return nil
        }
        return { onSave(id) }
    }

    private func keepLatestInView(_ section: PlaylistBuilderSection?, with proxy: ScrollViewProxy) {
        guard let section else {
            return
        }
        if section.madeDraft {
            proxy.scrollTo(Self.requestRowID(section.id), anchor: .top)
        } else if section.card == .none {
            proxy.scrollTo(Self.requestRowID(section.id), anchor: .bottom)
        } else {
            proxy.scrollTo(Self.cardRowID(section.id), anchor: .bottom)
        }
    }

    private static func requestRowID(_ id: Int) -> String {
        "request-\(id)"
    }

    private static func cardRowID(_ id: Int) -> String {
        "card-\(id)"
    }
}
