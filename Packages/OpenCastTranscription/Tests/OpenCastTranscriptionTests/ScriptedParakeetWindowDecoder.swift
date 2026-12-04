@testable import OpenCastTranscription

struct ScriptedParakeetWindowDecoder: ParakeetWindowDecoding {
    var tokensByWindow: [Int: [ParakeetToken]]

    func tokens(in window: ParakeetAudioWindow) throws -> [ParakeetToken] {
        tokensByWindow[window.index] ?? []
    }
}
