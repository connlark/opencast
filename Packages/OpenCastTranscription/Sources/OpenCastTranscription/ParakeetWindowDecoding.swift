import CoreML

protocol ParakeetWindowDecoding {
    /// Token times are seconds from the window's first sample.
    func tokens(in window: ParakeetAudioWindow) throws -> [ParakeetToken]
}

protocol ParakeetWindowDecoderLoading: Sendable {
    func loadDecoder(
        model: OpenCastParakeetModel,
        location: OpenCastWhisperModelLocation,
        computeUnits: MLComputeUnits
    ) async throws -> any ParakeetWindowDecoding
}
