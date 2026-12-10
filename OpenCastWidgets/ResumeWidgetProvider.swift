import Foundation
import WidgetKit

struct ResumeWidgetProvider: TimelineProvider {
    private static let maximumEntries = 60

    func placeholder(in context: Context) -> ResumeWidgetEntry {
        ResumeWidgetEntry(date: .now, snapshot: ResumeWidgetSnapshot(episodeID: "preview", title: "Your next listen", showTitle: "OpenCast", updatedAt: .now, progressBucket: 0, artwork: nil, playback: nil))
    }

    func getSnapshot(in context: Context, completion: @escaping (ResumeWidgetEntry) -> Void) {
        completion(readEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ResumeWidgetEntry>) -> Void) {
        let entry = readEntry()
        let dates = entry.snapshot?.tileChangeDates(after: entry.date, limit: Self.maximumEntries) ?? []
        let entries = [entry] + dates.prefix(Self.maximumEntries - 1).map {
            ResumeWidgetEntry(date: $0, snapshot: entry.snapshot)
        }
        // A scheduled entry that stops the tile can leave the Toggle on; a new timeline redraws it.
        let isPlaying = entry.snapshot?.tile(at: entry.date).isPlaying == true
        completion(Timeline(entries: entries, policy: isPlaying ? .atEnd : .never))
    }

    private func readEntry() -> ResumeWidgetEntry {
        let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ResumeWidgetSnapshot.appGroup)
        return ResumeWidgetEntry(date: .now, snapshot: try? ResumeWidgetSnapshot.read(from: directory))
    }
}
