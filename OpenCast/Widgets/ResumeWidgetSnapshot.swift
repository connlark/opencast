import Foundation

nonisolated struct ResumeWidgetSnapshot: Codable, Equatable, Sendable {
    static let appGroup = "group.com.connor.opencast"
    static let kind = "OpenCastResume"
    static let filename = "resume-widget.json"
    static let maximumBytes = 256 * 1024
    static let staleInterval: TimeInterval = 24 * 60 * 60

    nonisolated struct Playback: Codable, Equatable, Sendable {
        let isPlaying: Bool
        let position: TimeInterval
        let duration: TimeInterval?
        let advanceRate: Double
    }

    nonisolated struct Tile: Equatable, Sendable {
        let isPlaying: Bool
        let timeLeft: TimeInterval?
    }

    var version = 1
    let episodeID: String
    let title: String
    let showTitle: String
    let updatedAt: Date
    let progressBucket: Int
    let artwork: Data?
    let playback: Playback?

    func isStale(at date: Date) -> Bool {
        date.timeIntervalSince(updatedAt) > Self.staleInterval || updatedAt.timeIntervalSince(date) > 300
    }

    func tile(at date: Date) -> Tile {
        guard let playback, !isStale(at: date) else {
            return Tile(isPlaying: false, timeLeft: nil)
        }
        guard let duration = playback.duration else {
            return Tile(isPlaying: playback.isPlaying, timeLeft: nil)
        }
        let timeLeft = duration - playback.position - playback.advanceRate * max(0, date.timeIntervalSince(updatedAt))
        guard timeLeft > 0 else {
            return Tile(isPlaying: false, timeLeft: nil)
        }
        return Tile(isPlaying: playback.isPlaying, timeLeft: timeLeft)
    }

    func tileChangeDates(after date: Date, limit: Int) -> [Date] {
        let staleDate = updatedAt.addingTimeInterval(Self.staleInterval + 1)
        var dates: [Date] = []
        if let playback, let duration = playback.duration, playback.advanceRate > 0,
           let timeLeft = tile(at: date).timeLeft {
            var minutesLeft = (timeLeft / 60).rounded(.up) - 1
            while minutesLeft >= 0, dates.count < limit {
                // One second late, like the stale date: an entry dated at the boundary itself can
                // still round up to the minute before it.
                let boundary = updatedAt.addingTimeInterval(
                    (duration - playback.position - minutesLeft * 60) / playback.advanceRate + 1
                )
                // A length too large for minute arithmetic yields boundaries that repeat or have passed.
                guard boundary.timeIntervalSinceReferenceDate > (dates.last ?? date).timeIntervalSinceReferenceDate,
                      boundary.timeIntervalSinceReferenceDate < staleDate.timeIntervalSinceReferenceDate
                else {
                    break
                }
                dates.append(boundary)
                minutesLeft -= 1
            }
        }
        if dates.count < limit, date.timeIntervalSinceReferenceDate < staleDate.timeIntervalSinceReferenceDate {
            dates.append(staleDate)
        }
        return dates
    }

    func validate() throws {
        guard version == 1, !episodeID.isEmpty, episodeID.count <= 512, !title.isEmpty,
              title.count <= 512, showTitle.count <= 512, progressBucket >= 0,
              (artwork?.count ?? 0) <= 128 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        if let playback {
            guard playback.position.isFinite, playback.position >= 0,
                  playback.advanceRate.isFinite, playback.advanceRate >= 0,
                  playback.isPlaying || playback.advanceRate == 0,
                  playback.duration.map({ $0.isFinite && $0 > 0 }) ?? true
            else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    static func read(from directory: URL?) throws -> Self? {
        guard let directory else { return nil }
        let url = directory.appending(path: filename)
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true, (values.fileSize ?? 0) <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
            let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
            try value.validate()
            return value
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }
}
