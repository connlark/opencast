import CoreML

protocol ParakeetWindowDecoding: Sendable {
    /// Token times are seconds from the window's first sample.
    @concurrent func tokens(in window: ParakeetAudioWindow) async throws -> [ParakeetToken]
}

protocol ParakeetWindowDecoderLoading: Sendable {
    func loadDecoder(
        model: OpenCastParakeetModel,
        location: OpenCastWhisperModelLocation,
        computeUnits: MLComputeUnits
    ) async throws -> any ParakeetWindowDecoding
}
