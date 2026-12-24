nonisolated struct PauseShorteningTimeline: Sendable {
    /// From here to the next span both clocks advance together.
    private struct Span {
        let outputFrame: Int
        let episodeFrame: Int
    }

    private var spans: [Span]
    private(set) var outputEnd: Int
    private var episodeEnd: Int

    init(outputStart: Int, episodeStart: Int) {
        spans = [Span(outputFrame: outputStart, episodeFrame: episodeStart)]
        outputEnd = outputStart
        episodeEnd = episodeStart
    }

    mutating func append(_ block: PauseShorteningBlock) {
        if block.episodeFrames.lowerBound != episodeEnd {
            spans.append(Span(outputFrame: outputEnd, episodeFrame: block.episodeFrames.lowerBound))
        }
        spans += block.splices.map {
            Span(outputFrame: outputEnd + $0.frame, episodeFrame: $0.episodeFrame)
        }
        outputEnd += block.frameCount
        episodeEnd = block.episodeFrames.upperBound
    }

    func episodeFrame(atOutputFrame outputFrame: Int) -> Int {
        let outputFrame = min(outputFrame, outputEnd)
        let span = spans.last { $0.outputFrame <= outputFrame } ?? spans[0]
        return span.episodeFrame + max(0, outputFrame - span.outputFrame)
    }

    /// The first output frame at which `episodeFrame` has been reached; a removed frame is reached
    /// at its splice. Nil when the queue does not reach it.
    func outputFrame(reachingEpisodeFrame episodeFrame: Int) -> Int? {
        guard episodeFrame <= episodeEnd else {
            return nil
        }
        let span = spans.last { $0.episodeFrame <= episodeFrame } ?? spans[0]
        let next = spans.first { $0.episodeFrame > episodeFrame }
        let reached = span.outputFrame + max(0, episodeFrame - span.episodeFrame)
        return min(reached, next?.outputFrame ?? outputEnd)
    }

    mutating func discard(beforeOutputFrame outputFrame: Int) {
        let current = spans.lastIndex { $0.outputFrame <= outputFrame } ?? 0
        spans.removeFirst(current)
    }
}
