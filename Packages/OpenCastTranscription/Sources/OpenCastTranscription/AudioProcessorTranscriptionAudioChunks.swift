@preconcurrency import WhisperKit

struct AudioProcessorTranscriptionAudioChunks: OpenCastTranscriptionAudioChunks {
    var chunks: AudioFileChunks

    var expectedSampleCount: Int? {
        chunks.expectedSampleCount
    }

    @concurrent mutating func next() async throws -> [Float]? {
        try chunks.next { buffer in
            guard let channelData = buffer.floatChannelData else {
                return []
            }
            return Array(UnsafeBufferPointer(start: channelData[0], count: Int(buffer.frameLength)))
        }
    }
}
