import Foundation
@testable import OpenCastTranscription

struct ChunkedAudioLoader: OpenCastTranscriptionAudioLoading {
    var chunks: [Result<[Float], any Error>]
    var heard: ParakeetHeardAudio?
    var hold: ParakeetWindowHold?

    func samples(from audioFileURL: URL, clipStart: TimeInterval, clipDuration: TimeInterval?) async throws -> [Float] {
        try chunks.flatMap { try $0.get() }
    }

    @concurrent func audioChunks(from audioFileURL: URL) async throws -> any OpenCastTranscriptionAudioChunks {
        Chunks(chunks: chunks, heard: heard, hold: hold)
    }

    private struct Chunks: OpenCastTranscriptionAudioChunks {
        var chunks: [Result<[Float], any Error>]
        var heard: ParakeetHeardAudio?
        var hold: ParakeetWindowHold?
        var askCount = 0

        var expectedSampleCount: Int? {
            nil
        }

        @concurrent mutating func next() async throws -> [Float]? {
            heard?.chunkAsked()
            try await hold?.wait(for: askCount)
            askCount += 1
            guard !chunks.isEmpty else {
                return nil
            }
            return try chunks.removeFirst().get()
        }
    }
}
