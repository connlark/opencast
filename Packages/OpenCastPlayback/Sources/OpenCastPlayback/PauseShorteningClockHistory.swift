import Foundation

/// The speeds the synchronizer's clock has run at. The sound comes out an output latency behind
/// that clock, and what is still on its way left at the speed of its own moment. Time the clock
/// spent stopped does not count.
nonisolated struct PauseShorteningClockHistory: Sendable {
    private struct Span {
        let frame: Int
        let seconds: TimeInterval
        let framesPerSecond: Double
    }

    private var spans: [Span] = []

    mutating func change(rate: Double, at frame: Int) {
        guard rate > 0 else {
            return
        }
        spans.append(Span(
            frame: frame,
            seconds: seconds(atFrame: frame),
            framesPerSecond: rate * Double(PauseShorteningFormat.framesPerSecond)
        ))
    }

    /// Where the clock was, or will be, `seconds` of running away from `frame`.
    func frame(_ seconds: TimeInterval, from frame: Int) -> Double {
        let target = self.seconds(atFrame: frame) + seconds
        guard let span = spans.last(where: { $0.seconds <= target }) ?? spans.first else {
            return Double(frame)
        }
        return Double(span.frame) + (target - span.seconds) * span.framesPerSecond
    }

    mutating func discard(beforeFrame frame: Int) {
        spans.removeFirst(spans.lastIndex { $0.frame <= frame } ?? 0)
    }

    private func seconds(atFrame frame: Int) -> TimeInterval {
        guard let span = spans.last(where: { $0.frame <= frame }) ?? spans.first else {
            return 0
        }
        return span.seconds + Double(frame - span.frame) / span.framesPerSecond
    }
}
