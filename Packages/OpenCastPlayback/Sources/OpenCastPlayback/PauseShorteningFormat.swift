import AVFoundation
import OpenCastPauseShortening

nonisolated enum PauseShorteningFormat {
    static let framesPerSecond = PauseShortener.sampleRate

    static var pcm: AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(framesPerSecond),
            channels: 2,
            interleaved: true
        )!
    }

    static func seconds(_ frames: Int) -> TimeInterval {
        Double(frames) / Double(framesPerSecond)
    }

    /// Held within what any file can last, because a corrupt position would overflow.
    static func frames(_ seconds: TimeInterval, rounding: FloatingPointRoundingRule) -> Int {
        Int((min(max(seconds, 0), 1e9) * Double(framesPerSecond)).rounded(rounding))
    }

    static func time(_ frames: Int) -> CMTime {
        CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(framesPerSecond))
    }

    static func frames(_ time: CMTime, rounding: CMTimeRoundingMethod) -> Int {
        Int(time.convertScale(CMTimeScale(framesPerSecond), method: rounding).value)
    }
}

extension AVSampleBufferRenderSynchronizer {
    nonisolated var currentFrame: Int {
        PauseShorteningFormat.frames(currentTime(), rounding: .roundTowardZero)
    }
}
