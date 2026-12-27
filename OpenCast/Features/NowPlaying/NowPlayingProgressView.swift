import OpenCastPlayback
import SwiftUI

struct NowPlayingProgressView: View {
    let duration: TimeInterval?
    let displayedPosition: TimeInterval
    let zones: [PlaybackSkipZone]
    var displayOnlyZones: [PlaybackSkipZone] = []
    /// Drawn on a rail under the slider: the stock tick initializer makes the slider discrete
    /// and snap to its ticks, which breaks scrubbing.
    var chapterBoundaries: [TimeInterval] = []
    var noteTimestamps: [TimeInterval] = []
    @Binding var scrubPosition: TimeInterval
    let onEditingChanged: (Bool) -> Void

    var body: some View {
        if let duration, duration.isFinite, duration > 0 {
            timeline(duration: duration)
        } else {
            VStack(spacing: 6) {
                Slider(value: .constant(0))
                Text("0:00").font(.caption)
            }
            .hidden()
            .overlay {
                Text("\(displayedPosition.formattedPlaybackDuration) elapsed")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("Playback Progress")
            }
        }
    }

    private func timeline(duration: TimeInterval) -> some View {
        let sliderUpperBound = max(duration, 1)
        let remaining = max(duration - displayedPosition, 0).formattedPlaybackDuration
        return VStack(spacing: 6) {
            Slider(
                value: $scrubPosition,
                in: 0...sliderUpperBound,
                onEditingChanged: onEditingChanged
            )
            .accessibilityHint(noteTimestamps.isEmpty ? "" : "Notes marked at " + noteTimestamps.sorted().map { $0.formattedPlaybackDuration }.joined(separator: ", "))
            .accessibilityLabel("Playback Progress")
            .accessibilityIdentifier("Playback Progress")
            .accessibilityValue("\(displayedPosition.formattedPlaybackDuration) elapsed, -\(remaining) remaining")

            let noteMarkers = Self.noteMarkers(duration: duration, timestamps: noteTimestamps)
            if !zones.isEmpty || !displayOnlyZones.isEmpty || !chapterMarkers.isEmpty || !noteMarkers.isEmpty {
                NowPlayingSkipZoneRail(
                    duration: sliderUpperBound,
                    zones: zones,
                    displayOnlyZones: displayOnlyZones,
                    chapterMarkers: chapterMarkers,
                    noteMarkers: noteMarkers
                )
            }

            HStack {
                Text(displayedPosition.formattedPlaybackDuration)
                    .monospacedDigit()
                Spacer()
                Text("-\(remaining)")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onChange(of: sliderUpperBound) { _, upperBound in
            scrubPosition = scrubPosition.clamped(to: 0...upperBound)
        }
    }

    private var chapterMarkers: [TimeInterval] {
        guard let duration, duration.isFinite, duration > 0 else {
            return []
        }
        return chapterBoundaries.filter { $0 > 0 && $0 < duration }
    }

    static func noteMarkers(duration: TimeInterval?, timestamps: [TimeInterval]) -> [TimeInterval] {
        guard let duration, duration.isFinite, duration > 0 else {
            return []
        }
        return timestamps.filter { $0.isFinite && $0 >= 0 && $0 <= duration }
    }
}
