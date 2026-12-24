nonisolated struct PauseShorteningBlock: Sendable {
    /// The blend over a removed stretch has ended at `frame` of the block, where `episodeFrame`
    /// is heard.
    struct Splice: Equatable {
        let frame: Int
        let episodeFrame: Int
    }

    /// Interleaved stereo.
    let samples: [Float]
    let episodeFrames: Range<Int>
    let splices: [Splice]

    var frameCount: Int { samples.count / 2 }
}
