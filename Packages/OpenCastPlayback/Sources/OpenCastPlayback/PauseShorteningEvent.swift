import Foundation

/// Every time is in the episode's own clock.
enum PauseShorteningEvent {
    case ready(duration: TimeInterval)
    /// About once per second of heard audio.
    case tick(episodeTime: TimeInterval)
    /// `lateness` is in seconds of heard audio.
    case boundary(time: TimeInterval, lateness: TimeInterval)
    case audibleChanged(isAudible: Bool)
    case ended
    case failed(any Error)
}
