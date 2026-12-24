@preconcurrency import AVFoundation
import Foundation
import OpenCastPauseShortening

@available(macOS 27, iOS 27, *)
nonisolated final class PauseShorteningProducer {
    /// An MP3 decoder started mid-file needs a run-in before its output is right.
    private static let runInFrames = PauseShorteningFormat.framesPerSecond / 10
    /// A stale header can overstate an MP3 by a few seconds, and the decoder stops at damage
    /// without an error. Only a larger shortfall is treated as damage.
    private static let toleratedShortfallFrames = 5 * PauseShorteningFormat.framesPerSecond

    let duration: TimeInterval

    private let startFrame: Int
    private let durationFrames: Int
    private let voiceBoost: PauseShorteningVoiceBoost
    private let shortener = PauseShortener()
    private var decoder: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>?
    private var decodedEnd: Int?
    private var blocks: [PauseShorteningBlock] = []

    init(asset: AVURLAsset, startTime: TimeInterval, voiceBoost: PauseShorteningVoiceBoost) async throws {
        let assetDuration = try await asset.load(.duration)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first,
              assetDuration.isNumeric, assetDuration > .zero
        else {
            throw PauseShorteningError.noAudio
        }
        let formats = try await track.load(.formatDescriptions)
        // An overtaken run must not reset Voice Boost under the run that replaced it.
        try Task.checkCancellation()
        let sourceFormat = formats.first?.audioStreamBasicDescription

        duration = assetDuration.seconds
        durationFrames = PauseShorteningFormat.frames(assetDuration, rounding: .roundTowardZero)
        startFrame = min(
            PauseShorteningFormat.frames(startTime, rounding: .toNearestOrAwayFromZero), durationFrames
        )
        self.voiceBoost = voiceBoost
        voiceBoost.beginRun(channelCount: sourceFormat?.mChannelsPerFrame == 1 ? 1 : 2)
        guard startFrame < durationFrames else {
            return
        }

        // The resampler starts on a source frame, so a start between two of them comes out shifted.
        let runInStart = max(0, startFrame - Self.runInFrames)
        let sharedStart = runInStart - runInStart % Self.sharedFrameInterval(sourceRate: sourceFormat?.mSampleRate)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: PauseShorteningFormat.time(sharedStart),
            duration: .positiveInfinity
        )
        decoder = reader.outputProvider(for: AVAssetReaderTrackOutput(
            track: track,
            outputSettings: PauseShorteningFormat.pcm.settings
        ))
        try reader.start()
    }

    func next() async throws -> PauseShorteningBlock? {
        while blocks.isEmpty, let decoder {
            let buffer = try await decoder.next()
            try Task.checkCancellation()
            if let buffer {
                shorten(buffer)
            } else {
                self.decoder = nil
                guard (decodedEnd ?? startFrame) >= durationFrames - Self.toleratedShortfallFrames else {
                    throw PauseShorteningError.audioEndedEarly
                }
                shortener.finish(emit: accept)
            }
        }
        return blocks.isEmpty ? nil : blocks.removeFirst()
    }

    /// Output frames that fall exactly on a source frame are this many apart.
    private static func sharedFrameInterval(sourceRate: Double?) -> Int {
        var divisor = PauseShorteningFormat.framesPerSecond
        var remainder = sourceRate.flatMap(Int.init(exactly:)) ?? 0
        while remainder != 0 {
            (divisor, remainder) = (remainder, divisor % remainder)
        }
        return PauseShorteningFormat.framesPerSecond / divisor
    }

    private func shorten(_ buffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) {
        guard case .dataBuffer(let data) = buffer.content else {
            return
        }
        let samples = [Float](unsafeUninitializedCapacity: data.count / MemoryLayout<Float>.size) { samples, count in
            count = samples.count
            data.copyBytes(to: UnsafeMutableRawBufferPointer(samples))
        }
        let bufferStart = decodedEnd ?? PauseShorteningFormat.frames(
            buffer.presentationTimeStamp,
            rounding: .roundHalfAwayFromZero
        )
        let bufferEnd = bufferStart + samples.count / 2
        decodedEnd = bufferEnd
        // Leaves out the run-in, and what a decoder can return past the duration.
        let frames = (startFrame..<durationFrames).clamped(to: bufferStart..<bufferEnd)
        let wanted = (2 * (frames.lowerBound - bufferStart))..<(2 * (frames.upperBound - bufferStart))
        samples.withUnsafeBufferPointer {
            shortener.process(UnsafeBufferPointer(rebasing: $0[wanted]), emit: accept)
        }
    }

    private func accept(_ block: PauseShortener.Block) {
        var samples = block.samples
        voiceBoost.process(&samples)
        var removedFrames = 0
        let splices = block.edits.map { edit in
            let blendEnd = edit.sourceFrame + edit.fadeFrames
            let frame = blendEnd - block.source.lowerBound - removedFrames
            removedFrames += edit.removedFrames
            return PauseShorteningBlock.Splice(
                frame: frame,
                episodeFrame: startFrame + blendEnd + edit.removedFrames
            )
        }
        blocks.append(PauseShorteningBlock(
            samples: samples,
            episodeFrames: (startFrame + block.source.lowerBound)..<(startFrame + block.source.upperBound),
            splices: splices
        ))
    }
}
