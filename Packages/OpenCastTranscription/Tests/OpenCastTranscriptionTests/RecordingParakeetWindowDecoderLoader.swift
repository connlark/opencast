import CoreML
@testable import OpenCastTranscription

struct RecordingParakeetWindowDecoderLoader: ParakeetWindowDecoderLoading {
    var name: String
    var record: ParakeetDecoderLoadRecord

    func loadDecoder(
        model: OpenCastParakeetModel,
        location: OpenCastWhisperModelLocation,
        computeUnits: MLComputeUnits
    ) async throws -> any ParakeetWindowDecoding {
        await record.load(name)
        return ScriptedParakeetWindowDecoder(tokensByWindow: [:])
    }
}
