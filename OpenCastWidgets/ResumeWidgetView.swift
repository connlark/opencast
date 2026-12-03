import SwiftUI
import WidgetKit

struct ResumeWidgetView: View {
    let entry: ResumeWidgetEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let snapshot = entry.snapshot {
                let tile = snapshot.tile(at: entry.date)
                HStack {
                    if let data = snapshot.artwork, let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: 44, height: 44).clipShape(.rect(cornerRadius: 8)).accessibilityHidden(true)
                    } else {
                        Image(systemName: "headphones").font(.title).foregroundStyle(.tint)
                    }
                    Spacer()
                    Toggle(
                        isOn: tile.isPlaying,
                        intent: SetOpenCastWidgetPlaybackIntent(episodeID: snapshot.episodeID, isPlaying: !tile.isPlaying)
                    ) {
                        EmptyView()
                    }
                    .toggleStyle(PlaybackToggleStyle())
                }
                Text(snapshot.title).font(.headline).lineLimit(2)
                Text(snapshot.showTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Group {
                    if let timeLeft = tile.timeLeft {
                        Text(timeLeft.formattedEpisodeRemaining)
                    } else {
                        Text(tile.isPlaying ? "Now Playing" : "Resume Playback")
                    }
                }
                .font(.caption).bold()
            } else {
                Image(systemName: "headphones").font(.largeTitle).foregroundStyle(.tint)
                Text("Ready when you are").font(.headline)
                Text("Choose an episode in OpenCast.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .widgetURL(URL(string: "opencast://open"))
    }
}

private struct PlaybackToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label(configuration.isOn ? "Pause" : "Play", systemImage: configuration.isOn ? "pause.fill" : "play.fill")
            .labelStyle(.iconOnly)
            .font(.title2)
            .foregroundStyle(.tint)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
    }
}
