import CoreML
@testable import OpenCastTranscription

struct ScriptedParakeetWindowDecoderLoader: ParakeetWindowDecoderLoading {
    var tokensByWindow: [Int: [ParakeetToken]]
    var hold: ParakeetWindowHold?

    func loadDecoder(
        model: OpenCastParakeetModel,
        location: OpenCastWhisperModelLocation,
        computeUnits: MLComputeUnits
    ) async throws -> any ParakeetWindowDecoding {
        ScriptedParakeetWindowDecoder(tokensByWindow: tokensByWindow, hold: hold)
    }
}
