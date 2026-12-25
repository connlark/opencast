import Foundation
import Synchronization

/// What the renderer holds and how far it has been heard, shared by the feed and the engine. A
/// write from a run that has been overtaken does nothing.
nonisolated final class PauseShorteningQueue: Sendable {
    struct Status {
        let outputEnd: Int
        /// Enough is queued to start the clock, or there is no more to come.
        let isPrimed: Bool
        let isFinished: Bool
        /// The output frame heard when the renderer dropped the rest. Nil while it holds its queue.
        let droppedAt: Int?
        let duration: TimeInterval?
    }

    /// The clock, and the output latency then.
    typealias Reading = (clockFrame: Int, outputLatency: TimeInterval)

    private struct State {
        var run = 0
        var timeline = PauseShorteningTimeline(outputStart: 0, episodeStart: 0)
        var primedOutputEnd = 0
        var isFinished = false
        var duration: TimeInterval?
        var boundaryFrames: [Int] = []
        var editCount = 0
        var removedFrames = 0
        var clock = PauseShorteningClockHistory()
        var outputLatency: TimeInterval = 0
        /// When the renderer was last known to hold its queue.
        var intact: Reading = (0, 0)
        var droppedAt: Int?

        var isPrimed: Bool {
            isFinished || timeline.outputEnd >= primedOutputEnd
        }

        /// A change of route can drop the queue, so a shorter latency waits until the renderer is
        /// known to have kept it: what was still on its way has not been heard.
        var heardLatency: TimeInterval {
            max(outputLatency, intact.outputLatency)
        }

        var outputFrameHeardIntact: Int {
            outputFrame(heardAtClockFrame: intact.clockFrame, outputLatency: intact.outputLatency)
        }

        func outputFrame(heardAtClockFrame clockFrame: Int, outputLatency: TimeInterval) -> Int {
            Int(clock.frame(-outputLatency, from: clockFrame).rounded())
        }
    }

    private let state = Mutex(State())

    var status: Status {
        state.withLock {
            Status(
                outputEnd: $0.timeline.outputEnd,
                isPrimed: $0.isPrimed,
                isFinished: $0.isFinished,
                droppedAt: $0.droppedAt,
                duration: $0.duration
            )
        }
    }

    var edits: (count: Int, removedFrames: Int) {
        state.withLock { ($0.editCount, $0.removedFrames) }
    }

    func begin(run: Int, outputStart: Int, episodeStart: Int, primingFrames: Int) {
        state.withLock {
            $0.run = run
            $0.timeline = PauseShorteningTimeline(outputStart: outputStart, episodeStart: episodeStart)
            $0.primedOutputEnd = outputStart + primingFrames
            $0.isFinished = false
            $0.clock = PauseShorteningClockHistory()
            $0.intact = (outputStart, $0.outputLatency)
            $0.droppedAt = nil
        }
    }

    func setBoundaries(_ episodeFrames: [Int]) {
        state.withLock { $0.boundaryFrames = episodeFrames }
    }

    func setDuration(_ duration: TimeInterval, run: Int) {
        state.withLock {
            if run == $0.run {
                $0.duration = duration
            }
        }
    }

    /// True when the engine has something to do: it can start the clock, or a boundary is now
    /// queued and can be scheduled.
    func append(_ block: PauseShorteningBlock, run: Int) -> Bool {
        state.withLock { state in
            guard run == state.run else {
                return false
            }
            let wasPrimed = state.isPrimed
            state.timeline.append(block)
            state.editCount += block.splices.count
            state.removedFrames += block.episodeFrames.count - block.frameCount
            return state.isPrimed != wasPrimed
                || state.boundaryFrames.contains { block.episodeFrames.contains($0 - 1) }
        }
    }

    func finish(run: Int, duration: TimeInterval?) {
        state.withLock {
            if run == $0.run {
                $0.duration = duration
                $0.isFinished = true
            }
        }
    }

    func clockDidChange(rate: Double, at clockFrame: Int) {
        state.withLock { $0.clock.change(rate: rate, at: clockFrame) }
    }

    func setOutputLatency(_ outputLatency: TimeInterval) {
        state.withLock { $0.outputLatency = outputLatency }
    }

    func reading(atClockFrame clockFrame: Int) -> Reading {
        state.withLock { (clockFrame, $0.outputLatency) }
    }

    /// True when a shorter latency now counts, which moves the frames the engine is waiting for.
    func rendererWasIntact(at reading: Reading, run: Int) -> Bool {
        state.withLock {
            guard run == $0.run else {
                return false
            }
            let previousLatency = $0.heardLatency
            $0.intact = (max($0.intact.clockFrame, reading.clockFrame), reading.outputLatency)
            return $0.heardLatency < previousLatency
        }
    }

    /// The clock runs on over a dropped queue, so without the frame it was dropped from only what
    /// was heard with the queue intact counts.
    func rendererDropped(fromOutputFrame outputFrame: Int?, run: Int) {
        state.withLock {
            if run == $0.run {
                $0.intact.clockFrame = outputFrame ?? $0.intact.clockFrame
                $0.droppedAt = $0.outputFrameHeardIntact
            }
        }
    }

    func outputFrame(heardAtClockFrame clockFrame: Int) -> Int {
        state.withLock {
            let frame = $0.outputFrame(heardAtClockFrame: clockFrame, outputLatency: $0.heardLatency)
            return min(frame, $0.droppedAt ?? frame, $0.timeline.outputEnd)
        }
    }

    func clockFrame(hearingOutputFrame outputFrame: Int) -> Int {
        state.withLock { Int($0.clock.frame($0.heardLatency, from: outputFrame).rounded(.up)) }
    }

    func episodeFrame(atOutputFrame outputFrame: Int) -> Int {
        state.withLock { $0.timeline.episodeFrame(atOutputFrame: outputFrame) }
    }

    func outputFrame(reachingEpisodeFrame episodeFrame: Int) -> Int? {
        state.withLock { $0.timeline.outputFrame(reachingEpisodeFrame: episodeFrame) }
    }

    /// Keeps what is needed to go back to where the renderer was last known to be intact.
    func discard(beforeOutputFrame outputFrame: Int) {
        state.withLock {
            let frame = min(outputFrame, $0.outputFrameHeardIntact)
            $0.timeline.discard(beforeOutputFrame: frame)
            $0.clock.discard(beforeFrame: frame)
        }
    }
}
