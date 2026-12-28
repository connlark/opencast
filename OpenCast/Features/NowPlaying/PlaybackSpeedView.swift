import OpenCastPlayback
import SwiftData
import SwiftUI

struct PlaybackSpeedView: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.modelContext) private var modelContext
    @State private var errorMessage: String?

    private var subscribedPodcastID: String? {
        guard let podcastID = appModel.playback.currentEpisode?.podcastID.rawValue,
              appModel.library.isActivelySubscribed(to: podcastID)
        else {
            return nil
        }
        return podcastID
    }

    private var isCustomForShow: Bool {
        subscribedPodcastID.flatMap(appModel.library.podcastPlaybackRateOverride(forPodcastID:)) != nil
    }

    private var hasOwnPauseShortening: Bool {
        subscribedPodcastID.flatMap(appModel.library.podcastPauseShorteningOverride(forPodcastID:)) != nil
    }

    private var customForShowBinding: Binding<Bool> {
        Binding(get: { isCustomForShow }, set: { setCustomForShow($0) })
    }

    private var pauseShorteningBinding: Binding<Bool> {
        Binding(
            get: { appModel.playbackSettings.isPauseShorteningEnabled },
            set: { setPauseShortening($0) }
        )
    }

    private var columnCount: Int {
        if dynamicTypeSize.isAccessibilitySize { return 1 }
        return dynamicTypeSize > .large ? 2 : 3
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Clever Speed", isOn: pauseShorteningBinding)
                        .accessibilityIdentifier("playback-speed-pause-shortening-toggle")
                    if subscribedPodcastID != nil {
                        Toggle("Custom for This Show", isOn: customForShowBinding)
                            .accessibilityIdentifier("playback-speed-custom-for-show-toggle")
                    }
                } header: {
                    if isCustomForShow, let showTitle = appModel.playback.currentEpisode?.podcastTitle {
                        Text("Speed for \(showTitle)")
                            .lineLimit(1)
                    }
                }

                Section {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columnCount),
                        spacing: 10
                    ) {
                        ForEach(PlaybackRateSteps.steps, id: \.self) { speed in
                            speedButton(speed)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                } footer: {
                    if isCustomForShow {
                        if hasOwnPauseShortening {
                            Text("Clever Speed is set for this show.")
                        } else {
                            Text("Clever Speed follows this device’s default.")
                        }
                    }
                }
            }
            .listSectionSpacing(16)
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle("Speed")
            .navigationBarTitleDisplayMode(.inline)
            .sensoryFeedback(.selection, trigger: appModel.playback.rate)
            .alert("Couldn’t Change Speed", item: $errorMessage) { _ in
            } message: { message in
                Text(message)
            }
        }
    }

    private func speedButton(_ speed: Float) -> some View {
        let selected = appModel.playback.rate == speed
        return Button {
            select(speed)
        } label: {
            HStack(spacing: 5) {
                if selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.bold())
                        .accessibilityHidden(true)
                }
                Text(speed.formattedSpeed)
                    .font(.title3.monospacedDigit().bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background {
                if selected {
                    Color.accentColor
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .clipShape(.rect(cornerRadius: 18))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func setCustomForShow(_ isOn: Bool) {
        guard let subscribedPodcastID else {
            return
        }
        let didSave = appModel.setPodcastPlaybackRateOverride(
            isOn ? appModel.playback.rate : nil,
            feedURL: subscribedPodcastID,
            modelContext: modelContext
        )
        if !didSave {
            errorMessage = appModel.library.lastErrorMessage
                ?? "This show’s speed could not be saved."
            appModel.library.clearLastError()
        }
    }

    private func setPauseShortening(_ isOn: Bool) {
        if !appModel.setPauseShorteningEnabled(isOn, modelContext: modelContext) {
            errorMessage = "Clever Speed could not be saved."
            appModel.playbackSettings.clearLastError()
        }
    }

    private func select(_ speed: Float) {
        if appModel.setPlaybackRate(speed, modelContext: modelContext) {
            dismiss()
        } else {
            errorMessage = appModel.playbackSettings.lastErrorMessage
                ?? "Playback speed could not be saved."
            appModel.playbackSettings.clearLastError()
        }
    }
}
