import Foundation

nonisolated struct ResumeWidgetCandidate: Equatable, Sendable {
    nonisolated struct Clock: Equatable, Sendable {
        let position: TimeInterval
        let readAt: Date
        let advanceRate: Double

        // An advancing position is the clock running, never a new publication by itself; a
        // stopped one is compared, because a paused seek can settle away from its target.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.advanceRate == rhs.advanceRate && (lhs.advanceRate > 0 || lhs.position == rhs.position)
        }
    }

    let episodeID: String
    let title: String
    let showTitle: String
    let artworkURL: URL?
    let artworkRevision: String?
    let progressBucket: Int
    let progressBoundaryID: Int
    let itemGeneration: Int
    let isPlaying: Bool
    let duration: TimeInterval?
    let clock: Clock
    var estimatedDuration: TimeInterval?
}
