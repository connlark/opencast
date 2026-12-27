import Foundation
import Testing
@testable import OpenCast

@Suite("Resume widget snapshots")
struct ResumeWidgetSnapshotTests {
    @Test("A stream outlasting the estimated length loses the countdown but keeps the Pause command")
    func streamOutlastsEstimate() throws {
        let json = """
        {"version":1,"episodeID":"stream","title":"Episode","showTitle":"Show","updatedAt":786000000,"progressBucket":0,
         "playback":{"isPlaying":true,"position":115,"estimatedDuration":120,"advanceRate":1}}
        """
        let snapshot = try JSONDecoder().decode(ResumeWidgetSnapshot.self, from: Data(json.utf8))
        try snapshot.validate()
        #expect(snapshot.tile(at: snapshot.updatedAt) == ResumeWidgetSnapshot.Tile(isPlaying: true, timeLeft: 5))
        #expect(snapshot.tile(at: snapshot.updatedAt.addingTimeInterval(6)) == ResumeWidgetSnapshot.Tile(isPlaying: true, timeLeft: nil))
        let dates = snapshot.tileChangeDates(after: snapshot.updatedAt, limit: 60)
        #expect(dates.map { $0.timeIntervalSince(snapshot.updatedAt) } == [6, 488])
    }

    @Test func freshStaleAbsentAndRemovedSnapshots() throws {
        let directory = URL.temporaryDirectory.appending(path: "widget-tests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try ResumeWidgetSnapshot.read(from: directory) == nil)
        let value = snapshot()
        let file = directory.appending(path: ResumeWidgetSnapshot.filename)
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
        #expect(try ResumeWidgetSnapshot.read(from: directory) == value)
        #expect(!value.isStale(at: value.updatedAt))
        #expect(value.isStale(at: value.updatedAt.addingTimeInterval(ResumeWidgetSnapshot.staleInterval + 1)))
        try FileManager.default.removeItem(at: file)
        #expect(try ResumeWidgetSnapshot.read(from: directory) == nil)
    }

    @Test func corruptAndOversizedSnapshotsAreRejected() throws {
        let directory = URL.temporaryDirectory.appending(path: "widget-tests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: ResumeWidgetSnapshot.filename)
        try Data(repeating: 0, count: ResumeWidgetSnapshot.maximumBytes + 1).write(to: file)
        #expect(throws: (any Error).self) { try ResumeWidgetSnapshot.read(from: directory) }
        try Data("{}".utf8).write(to: file)
        #expect(throws: (any Error).self) { try ResumeWidgetSnapshot.read(from: directory) }
    }

    @Test("A snapshot written by build 337 decodes, with no playback")
    func build337SnapshotDecodes() throws {
        let directory = URL.temporaryDirectory.appending(path: "widget-tests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let written = #"{"version":1,"episodeID":"stable-episode-id","title":"An Episode","showTitle":"A Show","updatedAt":786000000,"progressBucket":4}"#
        try Data(written.utf8).write(to: directory.appending(path: ResumeWidgetSnapshot.filename))
        let value = try #require(try ResumeWidgetSnapshot.read(from: directory))
        #expect(value.playback == nil)
    }

    @Test(
        "The time left counts down only while playing, and a stale, run-out or overdue tile offers Play",
        arguments: [
            (ResumeWidgetSnapshot.Playback(isPlaying: false, position: 600, duration: 3_600, advanceRate: 0), 120.0, ResumeWidgetSnapshot.Tile(isPlaying: false, timeLeft: 3_000)),
            (.init(isPlaying: true, position: 600, duration: 3_600, advanceRate: 1.5), 120, .init(isPlaying: true, timeLeft: 2_820)),
            (.init(isPlaying: true, position: 599.5, duration: 3_600, advanceRate: 1.5), 202.75, .init(isPlaying: true, timeLeft: 2_696.375)),
            (.init(isPlaying: true, position: 599.5, duration: 3_600, advanceRate: 1.5), 203, .init(isPlaying: false, timeLeft: 3_000.5)),
            (.init(isPlaying: true, position: 599.5, duration: 3_600, advanceRate: 1.5), 3_000, .init(isPlaying: false, timeLeft: 3_000.5)),
            (.init(isPlaying: true, position: 3_500, duration: 3_600, advanceRate: 1), 600, .init(isPlaying: false, timeLeft: nil)),
            (.init(isPlaying: true, position: 600, duration: 3_600, advanceRate: 0), 86_401, .init(isPlaying: false, timeLeft: nil)),
        ]
    )
    func tileAtDate(playback: ResumeWidgetSnapshot.Playback, secondsLater: TimeInterval, expected: ResumeWidgetSnapshot.Tile) {
        let value = snapshot(playback: playback)
        #expect(value.tile(at: value.updatedAt.addingTimeInterval(secondsLater)) == expected)
    }

    @Test(
        "A playing tile changes after each minute of time left until it stops playing, after zero or when its rewrite is overdue",
        arguments: zip(
            [
                ResumeWidgetSnapshot.Playback(isPlaying: true, position: 0, duration: 150, advanceRate: 1),
                .init(isPlaying: true, position: 0, duration: 150, advanceRate: 2),
                .init(isPlaying: true, position: 240, duration: 3_600, advanceRate: 2),
            ],
            [[31.0, 91, 151], [16.0, 46, 76], [31.0, 61, 91, 121, 151, 181, 182.5]]
        )
    )
    func tileChangeDates(playback: ResumeWidgetSnapshot.Playback, expected: [TimeInterval]) {
        let value = snapshot(playback: playback)
        let dates = value.tileChangeDates(after: value.updatedAt, limit: 60)
        #expect(dates.map { $0.timeIntervalSince(value.updatedAt) } == expected)
    }

    private func snapshot(playback: ResumeWidgetSnapshot.Playback? = nil) -> ResumeWidgetSnapshot {
        ResumeWidgetSnapshot(episodeID: "stable-episode-id", title: "An Episode", showTitle: "A Show", updatedAt: Date(timeIntervalSinceReferenceDate: 786_000_000), progressBucket: 4, artwork: nil, playback: playback)
    }
}
