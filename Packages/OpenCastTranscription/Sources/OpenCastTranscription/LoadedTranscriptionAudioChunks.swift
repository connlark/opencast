struct LoadedTranscriptionAudioChunks: OpenCastTranscriptionAudioChunks {
    let expectedSampleCount: Int?
    private var samples: [Float]?

    init(samples: [Float]) {
        expectedSampleCount = samples.count
        self.samples = samples
    }

    @concurrent mutating func next() async throws -> [Float]? {
        defer { samples = nil }
        return samples
    }
}
