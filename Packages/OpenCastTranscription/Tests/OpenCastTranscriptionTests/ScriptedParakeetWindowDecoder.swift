@testable import OpenCastTranscription

struct ScriptedParakeetWindowDecoder: ParakeetWindowDecoding {
    var tokensByWindow: [Int: [ParakeetToken]]
    var hold: ParakeetWindowHold?
    var heard: ParakeetHeardAudio?

    @concurrent func tokens(in window: ParakeetAudioWindow) async throws -> [ParakeetToken] {
        heard?.windowGiven(window)
        try await hold?.wait(for: window.index)
        return tokensByWindow[window.index] ?? []
    }
}
