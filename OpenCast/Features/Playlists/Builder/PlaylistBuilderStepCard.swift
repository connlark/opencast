import OpenCastAnalysis
import SwiftUI

struct PlaylistBuilderStepCard<Block: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsClosedSteps = false

    private let section: PlaylistBuilderSection
    private let card: PlaylistBuilderSection.Card
    private let today: PlaylistBuilderDay?
    private let activity: PlaylistBuilderSession.Activity
    private let waitingSince: Date?
    private let modelLabel: String
    private let block: Block

    init(
        section: PlaylistBuilderSection,
        today: PlaylistBuilderDay?,
        activity: PlaylistBuilderSession.Activity,
        waitingSince: Date?,
        modelLabel: String,
        @ViewBuilder block: () -> Block
    ) {
        self.section = section
        card = section.card
        self.today = today
        self.activity = activity
        self.waitingSince = waitingSince
        self.modelLabel = modelLabel
        self.block = block()
    }

    var body: some View {
        if card != .none {
            VStack(alignment: .leading, spacing: 0) {
                if case .closed(let limitWarning) = card {
                    PlaylistBuilderStepsSummaryRow(
                        count: section.steps.count,
                        limitWarning: limitWarning,
                        isOpen: showsClosedSteps,
                        toggle: toggleClosedSteps
                    )
                }
                if showsRows {
                    rows
                        .padding(.horizontal, 18)
                        .padding(.top, isClosed ? 0 : 15)
                        .padding(.bottom, 15)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular.interactive(isClosed), in: .rect(cornerRadius: 26))
            .animation(reduceMotion ? nil : .default, value: listedSteps.map(\.id))
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isClosed {
                Divider()
            }
            ForEach(listedSteps) { step in
                PlaylistBuilderStepRow(step: step, today: today)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if card == .running {
                PlaylistBuilderLiveRow(
                    runningStep: section.steps.last { $0.state == .running },
                    today: today,
                    activity: activity,
                    waitingSince: waitingSince,
                    modelLabel: modelLabel
                )
            }
            if case .open(let stopped) = card {
                outcome
                if stopped {
                    stoppedRow
                }
            }
        }
    }

    private var outcome: some View {
        Group(subviews: block) { subviews in
            if !subviews.isEmpty {
                if !section.steps.isEmpty {
                    Divider()
                        .padding(.vertical, 2)
                }
                ForEach(subviews) { subview in
                    subview
                }
            }
        }
    }

    private var stoppedRow: some View {
        HStack(alignment: .top, spacing: 12) {
            PlaylistBuilderStepGlyph(kind: .stopped)

            Text(PlaylistBuilderCopy.stopped)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    // A running step is drawn in the live row's place: when it finishes it slides in above that row.
    private var listedSteps: [PlaylistBuilderStep] {
        switch card {
        case .running: section.steps.filter { $0.state != .running }
        case .closed: showsClosedSteps ? section.steps : []
        case .open, .none: section.steps
        }
    }

    private var showsRows: Bool {
        !isClosed || showsClosedSteps
    }

    private var isClosed: Bool {
        if case .closed = card { true } else { false }
    }

    private func toggleClosedSteps() {
        withAnimation(reduceMotion ? nil : .default) {
            showsClosedSteps.toggle()
        }
    }
}
