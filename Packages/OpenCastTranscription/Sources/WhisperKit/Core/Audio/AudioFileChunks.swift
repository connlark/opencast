//  For licensing see accompanying LICENSE.md file.
//  Copyright © 2024 Argmax, Inc. All rights reserved.

import AVFoundation

/// OpenCast fork: the state of one sequential decode+resample pass, handing over the next
/// ten-minute chunk each time it is asked. Every chunk is read from the same file object in
/// order, so each caller that steps through one gets the same samples.
public struct AudioFileChunks {
    // Load 10m of audio at a time to reduce peak memory while converting
    // Particularly impactful for large audio files
    private static let chunkDuration: Double = 60 * 10

    /// Nil when not representable: a corrupt duration must not trap.
    public let expectedSampleCount: Int?
    private let audioFile: AVAudioFile
    private let channelMode: ChannelMode
    private let end: Double
    private var currentTime: Double

    public init(fromPath audioFilePath: String, channelMode: ChannelMode, startTime: Double?, endTime: Double?) throws {
        guard FileManager.default.fileExists(atPath: audioFilePath) else {
            throw WhisperError.loadAudioFailed("Resource path does not exist \(audioFilePath)")
        }
        let audioFileURL = URL(fileURLWithPath: audioFilePath)
        audioFile = try AVAudioFile(forReading: audioFileURL, commonFormat: .pcmFormatFloat32, interleaved: false)
        let inputSampleRate = audioFile.fileFormat.sampleRate
        let inputFrameCount = AVAudioFrameCount(audioFile.length)
        let inputDuration = Double(inputFrameCount) / inputSampleRate

        let start = startTime ?? 0
        end = min(endTime ?? inputDuration, inputDuration)

        let expectedSampleCount = (end - start) * Double(WhisperKit.sampleRate)
        if expectedSampleCount.isFinite, expectedSampleCount > 0 {
            self.expectedSampleCount = Int(exactly: expectedSampleCount.rounded(.up))
        } else {
            self.expectedSampleCount = nil
        }
        self.channelMode = channelMode
        currentTime = start
    }

    /// Hands the next chunk to `body` inside its own autorelease pool; nil once the end is reached.
    public mutating func next<Chunk>(_ body: (AVAudioPCMBuffer) throws -> Chunk) throws -> Chunk? {
        guard currentTime < end else {
            return nil
        }
        let chunkEnd = min(currentTime + Self.chunkDuration, end)

        let chunk = try autoreleasepool {
            let buffer = try AudioProcessor.loadAudio(
                fromFile: audioFile,
                channelMode: channelMode,
                startTime: currentTime,
                endTime: chunkEnd
            )
            return try body(buffer)
        }

        currentTime = chunkEnd
        return chunk
    }
}
