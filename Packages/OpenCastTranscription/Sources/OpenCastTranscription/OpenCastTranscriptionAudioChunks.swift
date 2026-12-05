protocol OpenCastTranscriptionAudioChunks {
    var expectedSampleCount: Int? { get }

    /// The next chunk of canonical 16 kHz mono Float32 PCM, which can be empty; nil once there is no more.
    @concurrent mutating func next() async throws -> [Float]?
}
