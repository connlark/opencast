import Foundation
@testable import OpenCastPlayback

@available(macOS 27, *)
@MainActor
final class PauseShorteningEventLog {
    weak var engine: PauseShorteningEngine?
    var handler: ((PauseShorteningEvent) -> Void)?
    private(set) var eventCount = 0
    private(set) var readyDurations: [TimeInterval] = []
    private(set) var boundaries: [(time: TimeInterval, lateness: TimeInterval, reportedAt: TimeInterval)] = []
    private(set) var endedCount = 0
    private(set) var failureCount = 0
    /// What the episode clock gained on heard audio lies between these, however late events
    /// arrive: the audio started after `measureGain` and before its event was recorded.
    private(set) var gainAtLeast: TimeInterval = 0
    private(set) var gainAtMost: TimeInterval = 0
    private var gainOrigin: (calledAt: ContinuousClock.Instant, time: TimeInterval, rate: Double)?
    private var audibleAt: ContinuousClock.Instant?

    /// Call before `play`.
    func measureGain(from time: TimeInterval, rate: Double) {
        gainOrigin = (.now, time, rate)
        audibleAt = nil
    }

    func record(_ event: PauseShorteningEvent) {
        eventCount += 1
        switch event {
        case .ready(let duration):
            readyDurations.append(duration)
        case .tick(let episodeTime):
            if let gainOrigin, let audibleAt {
                let advance = episodeTime - gainOrigin.time
                let now = ContinuousClock.now
                gainAtLeast = max(gainAtLeast, advance - (now - gainOrigin.calledAt) / .seconds(1) * gainOrigin.rate)
                gainAtMost = max(gainAtMost, advance - (now - audibleAt) / .seconds(1) * gainOrigin.rate)
            }
        case .boundary(let time, let lateness):
            boundaries.append((time, lateness, engine?.currentTime ?? 0))
        case .audibleChanged(let isAudible):
            if isAudible, audibleAt == nil {
                audibleAt = .now
            }
        case .ended:
            endedCount += 1
        case .failed:
            failureCount += 1
        }
        handler?(event)
    }
}
