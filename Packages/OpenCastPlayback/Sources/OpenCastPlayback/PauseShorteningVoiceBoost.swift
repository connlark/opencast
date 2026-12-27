import AudioToolbox
import Dispatch
import OpenCastPauseShortening
import OpenCastVoiceBoost

/// The producer is not real-time as the tap is, so it waits for the lock instead of letting a
/// contended buffer through dry.
nonisolated final class PauseShorteningVoiceBoost: @unchecked Sendable {
    private static let maximumFrames = 4_096

    private let lock = VoiceBoostAudioTapStateLock()
    private let diagnostics: VoiceBoostAudioTapDiagnostics?
    private var state: VoiceBoostAudioTapRuntimeState
    private var isPrepared = false

    init(
        configuration: VoiceBoostConfiguration,
        continuationState: VoiceBoostContinuationState?,
        diagnostics: VoiceBoostAudioTapDiagnostics?
    ) {
        self.diagnostics = diagnostics
        state = VoiceBoostAudioTapRuntimeState(configuration: configuration)
        if let continuationState {
            state.seedContinuationState(continuationState)
        }
    }

    /// `channelCount` is the file's. A mono file is boosted as mono, because loudness sums the
    /// channels and two copies of one would measure 3 dB louder.
    func beginRun(channelCount: Int) {
        let isFirstRun = lock.withLock {
            guard !isPrepared else {
                state.reset()
                return false
            }
            isPrepared = true
            state.prepare(
                maximumFrames: Self.maximumFrames,
                sampleRate: Double(PauseShortener.sampleRate),
                channelCount: channelCount,
                isFloat32: true,
                isNonInterleaved: false,
                isSupported: true
            )
            return true
        }
        if isFirstRun {
            diagnostics?.recordPrepare(
                sampleRate: Double(PauseShortener.sampleRate),
                channelCount: channelCount,
                isSupported: true
            )
        }
    }

    func end() {
        let wasPrepared = lock.withLock {
            defer { isPrepared = false }
            state.unprepare()
            return isPrepared
        }
        if wasPrepared {
            diagnostics?.recordUnprepare()
        }
    }

    func update(configuration: VoiceBoostConfiguration) {
        lock.withLock { state.update(configuration: configuration) }
    }

    func captureContinuationState() -> VoiceBoostContinuationState? {
        lock.withLock { state.captureContinuationState() }
    }

    func recordSourceError() {
        diagnostics?.recordSourceError()
    }

    /// Interleaved stereo, in place.
    func process(_ samples: inout [Float]) {
        samples.withUnsafeMutableBufferPointer { samples in
            for start in stride(from: 0, to: samples.count, by: 2 * Self.maximumFrames) {
                let end = min(start + 2 * Self.maximumFrames, samples.count)
                process(UnsafeMutableBufferPointer(rebasing: samples[start..<end]))
            }
        }
    }

    private func process(_ stereo: UnsafeMutableBufferPointer<Float>) {
        let startedAt = diagnostics.map { _ in DispatchTime.now().uptimeNanoseconds }
        let frameCount = stereo.count / 2
        let outcome = lock.withLock {
            guard state.channelCount == 1 else {
                return process(stereo, channelCount: 2, frameCount: frameCount)
            }
            // A drain still needs the processor. In full bypass, mono still replaces the right channel.
            if !state.configuration.isEnabled, state.phase == .bypassed {
                for frame in 0..<frameCount {
                    stereo[2 * frame + 1] = stereo[2 * frame]
                }
                return .bypassedDisabled
            }
            return withUnsafeTemporaryAllocation(of: Float.self, capacity: frameCount) { mono in
                for frame in 0..<frameCount {
                    mono[frame] = stereo[2 * frame]
                }
                let outcome = process(mono, channelCount: 1, frameCount: frameCount)
                for frame in 0..<frameCount {
                    stereo[2 * frame] = mono[frame]
                    stereo[2 * frame + 1] = mono[frame]
                }
                return outcome
            }
        }
        diagnostics?.recordProcess(
            frameCount: frameCount,
            outcome: outcome,
            durationNanoseconds: startedAt.map { DispatchTime.now().uptimeNanoseconds - $0 }
        )
    }

    private func process(
        _ samples: UnsafeMutableBufferPointer<Float>,
        channelCount: Int,
        frameCount: Int
    ) -> VoiceBoostTapProcessOutcome {
        var bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channelCount),
                mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(samples.baseAddress)
            )
        )
        return state.process(bufferList: &bufferList, frameCount: frameCount)
    }
}
