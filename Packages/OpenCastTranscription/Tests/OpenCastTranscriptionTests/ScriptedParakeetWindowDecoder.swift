@testable import OpenCastTranscription

struct ScriptedParakeetWindowDecoder: ParakeetWindowDecoding {
    var tokensByWindow: [Int: [ParakeetToken]]
    var hold: ParakeetWindowHold?

    @concurrent func tokens(in window: ParakeetAudioWindow) async throws -> [ParakeetToken] {
        try await hold?.wait(for: window.index)
        return tokensByWindow[window.index] ?? []
    }
}
