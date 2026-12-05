import Foundation

/// A run's audio, asked for a chunk at a time: `samples` holds the episode's samples from
/// `startIndex` to the last decoded.
struct ParakeetHeldAudio {
    private var chunks: any OpenCastTranscriptionAudioChunks
    private(set) var samples: [Float] = []
    private(set) var startIndex = 0
    private(set) var isComplete = false
    private(set) var decodeDuration: Duration = .zero

    init(chunks: any OpenCastTranscriptionAudioChunks) {
        self.chunks = chunks
    }

    var endIndex: Int {
        startIndex + samples.count
    }

    var decodedDuration: TimeInterval {
        Double(endIndex) / Double(ParakeetTranscriptionService.sampleRate)
    }

    var audioDuration: TimeInterval {
        Double(isComplete ? endIndex : chunks.expectedSampleCount ?? endIndex) / Double(ParakeetTranscriptionService.sampleRate)
    }

    /// Lets go of every sample before `index` first, copying the rest out so that no slice keeps
    /// an earlier chunk's storage.
    @concurrent mutating func ask(keepingFrom index: Int) async throws {
        try Task.checkCancellation()
        if index > startIndex {
            samples = Array(samples[(index - startIndex)...])
            startIndex = index
        }
        let decodeStart = ContinuousClock.now
        let chunk = try await chunks.next()
        decodeDuration += decodeStart.duration(to: .now)
        try Task.checkCancellation()
        if let chunk {
            samples.append(contentsOf: chunk)
        } else {
            isComplete = true
        }
    }
}
