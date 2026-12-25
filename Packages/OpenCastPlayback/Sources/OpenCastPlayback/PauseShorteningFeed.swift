@preconcurrency import AVFoundation
import Foundation

@available(macOS 27, iOS 27, *)
actor PauseShorteningFeed {
    enum Interruption {
        case flushSuggested
        case ranDry
    }

    /// Its own queue, because long work elsewhere can fill the cooperative pool.
    private let executor = DispatchSerialQueue(label: "com.connor.opencast.pause-shortening", qos: .userInitiated)
    private let asset: AVURLAsset
    private let progressiveReader: GrowingMP3Reader?
    private let synchronizer: AVSampleBufferRenderSynchronizer
    private let receiver: AVSampleBufferAudioRenderer.Receiver
    private let voiceBoost: PauseShorteningVoiceBoost
    private let queue: PauseShorteningQueue
    private let format = PauseShorteningFormat.pcm.formatDescription
    private let notifyEngine: @Sendable () -> Void

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }

    init(
        asset: AVURLAsset,
        synchronizer: AVSampleBufferRenderSynchronizer,
        voiceBoost: PauseShorteningVoiceBoost,
        queue: PauseShorteningQueue,
        progressiveDownload: ProgressiveMP3Download?,
        notifyEngine: @escaping @Sendable () -> Void
    ) {
        self.asset = asset
        progressiveReader = progressiveDownload.map { GrowingMP3Reader(download: $0) }
        self.synchronizer = synchronizer
        receiver = synchronizer.sampleBufferReceiver(adding: AVSampleBufferAudioRenderer())
        self.voiceBoost = voiceBoost
        self.queue = queue
        self.notifyEngine = notifyEngine
    }

    func play(
        run: Int,
        from startTime: TimeInterval,
        outputStart: Int,
        primingFrames: Int,
        after previousRun: Task<Void, Never>?,
        refilling: Bool,
        buffered: @MainActor @Sendable () throws -> Int
    ) async throws -> Interruption {
        if let previousRun, progressiveReader != nil {
            // A paused renderer can hold the old enqueue. Release it before waiting.
            // Even an overtaken seek must wait its turn for the shared packet index.
            receiver.flush()
            await previousRun.value
            try Task.checkCancellation()
        } else {
            try Task.checkCancellation()
            receiver.flush()
        }
        do {
            let producer = try await PauseShorteningProducer(
                asset: asset, startTime: startTime, voiceBoost: voiceBoost, progressiveReader: progressiveReader
            )
            if let duration = producer.duration {
                queue.setDuration(duration, run: run)
            }

            var start = outputStart
            var pending: [PauseShorteningBlock] = []
            if refilling {
                var frames = 0
                while frames < primingFrames, let next = try await producer.next() {
                    try Task.checkCancellation()
                    pending.append(next)
                    frames += next.frameCount
                }
                pending.reverse()
                start = try await buffered()
            }
            var outputFrame = start
            while true {
                let next = pending.isEmpty ? try await producer.next() : pending.removeLast()
                guard let block = next else { break }
                // A stopped renderer may never ask for the whole priming amount.
                let mustNotWait = outputFrame < start + primingFrames
                guard let clockFrame = try await enqueue(
                    Self.audio(block.samples), at: outputFrame, immediately: mustNotWait, run: run
                ) else {
                    return .flushSuggested
                }
                // The clock runs on over an empty queue, so this block came too late to be heard.
                guard clockFrame < outputFrame else {
                    return .ranDry
                }
                outputFrame += block.frameCount
                if queue.append(block, run: run) {
                    notifyEngine()
                }
            }
            queue.finish(run: run, duration: producer.duration)
            notifyEngine()
            try await enqueueSilence(from: outputFrame, run: run)
            return .flushSuggested
        } catch {
            if !Task.isCancelled {
                voiceBoost.recordSourceError()
            }
            throw error
        }
    }

    func stop() {
        receiver.flush()
        voiceBoost.end()
    }

    /// A dropped queue is reported only by the next enqueue, so the feed keeps enqueueing while
    /// the end of the episode is still being heard.
    private func enqueueSilence(from start: Int, run: Int) async throws {
        let halfSecond = PauseShorteningFormat.framesPerSecond / 2
        let silence = Self.audio([Float](repeating: 0, count: 2 * halfSecond))
        var outputFrame = start
        while try await enqueue(silence, at: outputFrame, immediately: false, run: run) != nil {
            outputFrame += halfSecond
        }
    }

    private static func audio(_ samples: [Float]) -> CMReadOnlyDataBlockBuffer {
        CMReadOnlyDataBlockBuffer(samples.withUnsafeBytes { Data($0) })
    }

    private func enqueue(
        _ audio: CMReadOnlyDataBlockBuffer,
        at outputFrame: Int,
        immediately: Bool,
        run: Int
    ) async throws -> Int? {
        // The run that overtook this one may already have flushed and filled the renderer.
        try Task.checkCancellation()
        let buffer = CMReadySampleBuffer(CMReadySampleBuffer(
            audioDataBuffer: audio,
            formatDescription: format,
            sampleCount: audio.count / (2 * MemoryLayout<Float>.size),
            presentationTimeStamp: PauseShorteningFormat.time(outputFrame)
        ))
        // The renderer can drop its queue as soon as it has accepted the buffer.
        let reading = queue.reading(atClockFrame: synchronizer.currentFrame)
        let result = immediately ? receiver.enqueueImmediately(buffer) : try await receiver.enqueue(buffer)
        switch result {
        case .enqueued:
            break
        case .enqueuedWithSuggestedFlush(let reasons):
            for case .wasFlushedAutomatically(let time) in reasons {
                queue.rendererDropped(
                    fromOutputFrame: time.isNumeric ? PauseShorteningFormat.frames(time, rounding: .roundTowardZero) : nil,
                    run: run
                )
            }
            return nil
        case .cancelledDueToFlush:
            throw CancellationError()
        case .cancelledDueToError(let error):
            throw error
        @unknown default:
            break
        }
        if queue.rendererWasIntact(at: reading, run: run) {
            notifyEngine()
        }
        return synchronizer.currentFrame
    }
}
