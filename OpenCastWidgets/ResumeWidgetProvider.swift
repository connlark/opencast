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
        completion(Timeline(entries: entries, policy: dates.count < Self.maximumEntries ? .never : .atEnd))
    }

    private func readEntry() -> ResumeWidgetEntry {
        let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ResumeWidgetSnapshot.appGroup)
        return ResumeWidgetEntry(date: .now, snapshot: try? ResumeWidgetSnapshot.read(from: directory))
    }
}
