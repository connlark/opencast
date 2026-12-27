import Foundation

nonisolated struct ResumeWidgetSnapshot: Codable, Equatable, Sendable {
    static let appGroup = "group.com.connor.opencast"
    static let kind = "OpenCastResume"
    static let filename = "resume-widget.json"
    static let maximumBytes = 256 * 1024
    static let staleInterval: TimeInterval = 24 * 60 * 60
    static let progressBucketLength: TimeInterval = 300
    private static let positionReadInterval: TimeInterval = 1
    private static let publicationLatency: TimeInterval = 2

    nonisolated struct Playback: Codable, Equatable, Sendable {
        let isPlaying: Bool
        let position: TimeInterval
        let duration: TimeInterval?
        let advanceRate: Double
        var estimatedDuration: TimeInterval?

        var displayedDuration: TimeInterval? { duration ?? estimatedDuration }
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
        let overdueSince = rewriteOverdueDate.flatMap {
            date.timeIntervalSinceReferenceDate >= $0.timeIntervalSinceReferenceDate ? $0 : nil
        }
        let isPlaying = playback.isPlaying && overdueSince == nil
        guard let duration = playback.displayedDuration else {
            return Tile(isPlaying: isPlaying, timeLeft: nil)
        }
        let elapsed = max(0, (overdueSince ?? date).timeIntervalSince(updatedAt))
        let timeLeft = duration - playback.position - playback.advanceRate * elapsed
        guard timeLeft > 0 else {
            return Tile(isPlaying: playback.duration == nil && isPlaying, timeLeft: nil)
        }
        // The count ran past a write the app missed, so the written position is nearer the truth.
        return Tile(isPlaying: isPlaying, timeLeft: overdueSince == nil ? timeLeft : duration - playback.position)
    }

    // The second boundary past the position, so one missed bucket write does not stop a living app's tile.
    private var rewriteOverdueDate: Date? {
        guard let playback, playback.advanceRate > 0 else {
            return nil
        }
        let secondBucket = ((playback.position / Self.progressBucketLength).rounded(.down) + 2) * Self.progressBucketLength
        let episodeSeconds = secondBucket + Self.positionReadInterval - playback.position
        return updatedAt.addingTimeInterval(episodeSeconds / playback.advanceRate + Self.publicationLatency)
    }

    func tileChangeDates(after date: Date, limit: Int) -> [Date] {
        let staleDate = updatedAt.addingTimeInterval(Self.staleInterval + 1)
        guard let playback, tile(at: date).isPlaying else {
            return date.timeIntervalSinceReferenceDate < staleDate.timeIntervalSinceReferenceDate ? [staleDate] : []
        }
        let stopDate = rewriteOverdueDate.flatMap {
            $0.timeIntervalSinceReferenceDate < staleDate.timeIntervalSinceReferenceDate ? $0 : nil
        } ?? staleDate
        var dates: [Date] = []
        if let duration = playback.displayedDuration, playback.advanceRate > 0, let timeLeft = tile(at: date).timeLeft {
            var minutesLeft = (timeLeft / 60).rounded(.up) - 1
            while minutesLeft >= 0, dates.count < limit {
                // One second late, like the stale date: an entry dated at the boundary itself can
                // still round up to the minute before it.
                let boundary = updatedAt.addingTimeInterval(
                    (duration - playback.position - minutesLeft * 60) / playback.advanceRate + 1
                )
                // A length too large for minute arithmetic yields boundaries that repeat or have passed.
                guard boundary.timeIntervalSinceReferenceDate > (dates.last ?? date).timeIntervalSinceReferenceDate,
                      boundary.timeIntervalSinceReferenceDate < stopDate.timeIntervalSinceReferenceDate
                else {
                    break
                }
                dates.append(boundary)
                minutesLeft -= 1
            }
        }
        if dates.count < limit, tile(at: dates.last ?? date).isPlaying {
            dates.append(stopDate)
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
                  playback.duration.map({ $0.isFinite && $0 > 0 }) ?? true,
                  playback.estimatedDuration.map({ $0.isFinite && $0 > 0 }) ?? true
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
