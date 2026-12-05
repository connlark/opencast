import CoreML
import Foundation

public actor ParakeetTranscriptionService {
    static let sampleRate = 16_000
    private static let overlapSampleCount = 3 * sampleRate
    private static let maximumWindowsInHand = 4

    private let model: OpenCastParakeetModel
    private let modelLocator: any OpenCastWhisperModelLocating
    private let computeUnits: MLComputeUnits
    private let decoderLoader: any ParakeetWindowDecoderLoading
    private let audioLoader: any OpenCastTranscriptionAudioLoading
    private var loadedDecoder: (modelFolder: URL, decoder: any ParakeetWindowDecoding)?
    private var unloadCount = 0
    private var recognitionsInFlight = 0
    private var recognitionEndWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        model: OpenCastParakeetModel,
        modelLocator: any OpenCastWhisperModelLocating,
        computeProfile: OpenCastTranscriptionComputeProfile
    ) {
        self.init(
            model: model,
            modelLocator: modelLocator,
            computeUnits: computeProfile.parakeetComputeUnits,
            decoderLoader: CoreMLParakeetWindowDecoderLoader(),
            audioLoader: AudioProcessorTranscriptionAudioLoader()
        )
    }

    init(
        model: OpenCastParakeetModel,
        modelLocator: any OpenCastWhisperModelLocating,
        computeUnits: MLComputeUnits,
        decoderLoader: any ParakeetWindowDecoderLoading,
        audioLoader: any OpenCastTranscriptionAudioLoading
    ) {
        self.model = model
        self.modelLocator = modelLocator
        self.computeUnits = computeUnits
        self.decoderLoader = decoderLoader
        self.audioLoader = audioLoader
    }

    public nonisolated func transcribe(
        _ request: OpenCastLongFormTranscriptionRequest
    ) -> AsyncThrowingStream<OpenCastLongFormTranscriptionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await performTranscribe(request, continuation: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    /// Returns once no recognition under way holds the decoder, in a chunk's decode or a window's prediction.
    public func unload() async {
        loadedDecoder = nil
        unloadCount += 1
        if recognitionsInFlight > 0 {
            await withCheckedContinuation { recognitionEndWaiters.append($0) }
        }
    }

    /// Loads the decoder as a run in front would and keeps nothing, so that Core ML's compile is
    /// done before a run needs it.
    public func prepare() async throws {
        let location = try modelLocator.modelLocation()
        _ = try await loadDecoder(at: location)
    }

    private func performTranscribe(
        _ request: OpenCastLongFormTranscriptionRequest,
        continuation: AsyncThrowingStream<OpenCastLongFormTranscriptionEvent, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: request.audioFileURL.path) else {
            throw OpenCastTranscriptionError.audioFileNotFound(request.audioFileURL)
        }
        let resumeStart = request.resumeStart ?? 0
        guard resumeStart.isFinite, resumeStart >= 0 else {
            throw OpenCastTranscriptionError.invalidResumeStart(resumeStart)
        }

        let clock = ContinuousClock()
        let pipelineStart = clock.now
        let location = try modelLocator.modelLocation()
        let decoder = try await decoder(for: location)
        let modelLoading = pipelineStart.duration(to: clock.now).timeInterval
        recognitionsInFlight += 1
        defer { endRecognition() }
        try Task.checkCancellation()

        let transcriptionStart = clock.now
        let rate = Double(Self.sampleRate)
        let hop = model.windowSampleCount - Self.overlapSampleCount
        let hopSeconds = Double(hop) / rate
        let overlapSeconds = Double(Self.overlapSampleCount) / rate
        // `audio` stays a local of this body that no child or async function captures, so that it
        // can be sent off the actor for each chunk's decode and back.
        try await withThrowingTaskGroup(of: (index: Int, tokens: Result<[ParakeetToken], any Error>).self) { windows in
            var audio = ParakeetHeldAudio(chunks: try await audioLoader.audioChunks(from: request.audioFileURL))
            let opening = transcriptionStart.duration(to: clock.now)
            while audio.endIndex == 0, !audio.isComplete {
                try await audio.ask(keepingFrom: 0)
            }
            guard audio.endIndex > 0 else {
                throw OpenCastTranscriptionError.emptyAudioClip(clipStart: 0, clipDuration: 0)
            }

            continuation.yield(.progress(OpenCastLongFormTranscriptionProgress(
                audioDuration: audio.audioDuration,
                completedDuration: resumeStart,
                checkpointCount: 0
            )))

            while resumeStart >= audio.decodedDuration, !audio.isComplete {
                let reachedWindowIndex = Self.firstWindowIndex(resumingAt: audio.decodedDuration, hopSeconds: hopSeconds)
                try await audio.ask(keepingFrom: reachedWindowIndex * hop)
            }
            guard resumeStart < audio.decodedDuration else {
                throw OpenCastTranscriptionError.invalidResumeStart(resumeStart)
            }
            if let clipEnd = request.clipEnd {
                guard clipEnd.isFinite, clipEnd > resumeStart else {
                    throw OpenCastTranscriptionError.invalidClipDuration(clipEnd - resumeStart)
                }
            }
            func availableSampleCount() -> Int {
                guard let clipEnd = request.clipEnd else {
                    return audio.endIndex
                }
                return min(audio.endIndex, Int((min(clipEnd, audio.decodedDuration) * rate).rounded(.up)))
            }

            let firstWindowIndex = Self.firstWindowIndex(resumingAt: resumeStart, hopSeconds: hopSeconds)
            var assembler = ParakeetTranscriptAssembler(resumeStart: resumeStart, wordStartMarker: model.wordStartMarker)
            var checkpointCount = 0
            func collect(_ words: some Sequence<[ParakeetToken]>) {
                for word in words {
                    guard let completedDuration = assembler.append(word) else {
                        continue
                    }
                    checkpointCount += 1
                    continuation.yield(.checkpoint(OpenCastLongFormTranscriptionCheckpoint(
                        index: checkpointCount,
                        audioDuration: audio.audioDuration,
                        completedDuration: completedDuration,
                        segments: assembler.segments,
                        text: Self.joinedText(assembler.segments)
                    )))
                }
            }

            var windowIndex = firstWindowIndex
            var pending: [[ParakeetToken]] = []
            var nextWindowIndex = firstWindowIndex
            var lastWindowIndex: Int?
            var hasFailedWindow = false
            var finished: [Int: Result<[ParakeetToken], any Error>] = [:]
            func announceWindow() throws {
                try Task.checkCancellation()
                continuation.yield(.progress(OpenCastLongFormTranscriptionProgress(
                    audioDuration: audio.audioDuration,
                    completedDuration: max(resumeStart, Double(windowIndex * hop) / rate),
                    checkpointCount: checkpointCount,
                    currentWindowIndex: windowIndex
                )))
            }

            try announceWindow()
            while true {
                while lastWindowIndex == nil, !hasFailedWindow, nextWindowIndex < windowIndex + windowsInHandLimit {
                    try Task.checkCancellation()
                    let index = nextWindowIndex
                    let origin = index * hop
                    let sampleCount = availableSampleCount()
                    // A window starts once a sample beyond its end is in, or the last it may see is known.
                    guard audio.isComplete || sampleCount < audio.endIndex
                        || sampleCount - origin > model.windowSampleCount else {
                        try await audio.ask(keepingFrom: origin)
                        continue
                    }
                    let window = Self.window(
                        index: index,
                        origin: origin,
                        sampleCount: min(model.windowSampleCount, sampleCount - origin),
                        windowSampleCount: model.windowSampleCount,
                        samples: audio.samples,
                        samplesStart: audio.startIndex
                    )
                    windows.addTask { @concurrent in
                        do {
                            return (index, .success(try await decoder.tokens(in: window.get())))
                        } catch {
                            return (index, .failure(error))
                        }
                    }
                    if sampleCount - origin <= model.windowSampleCount {
                        lastWindowIndex = index
                    }
                    nextWindowIndex += 1
                }
                guard let (index, tokens) = try await windows.next() else {
                    break
                }
                finished[index] = tokens
                if case .failure = tokens {
                    hasFailedWindow = true
                }
                while let tokens = finished.removeValue(forKey: windowIndex) {
                    let offset = Double(windowIndex * hop) / rate
                    let words = ParakeetWindowJoin.words(
                        from: try tokens.get().map {
                            ParakeetToken(piece: $0.piece, start: $0.start + offset, end: $0.end + offset)
                        },
                        wordStartMarker: model.wordStartMarker
                    )
                    if windowIndex == firstWindowIndex {
                        pending = words
                    } else {
                        let joined = ParakeetWindowJoin.join(pending, words, overlap: offset...(offset + overlapSeconds))
                        collect(joined.earlier)
                        pending = joined.later
                    }
                    guard windowIndex != lastWindowIndex else {
                        break
                    }
                    windowIndex += 1
                    try announceWindow()
                }
            }
            collect(pending)
            assembler.finish()
            while !audio.isComplete {
                try await audio.ask(keepingFrom: audio.endIndex)
            }

            let audioLoading = (opening + audio.decodeDuration).timeInterval
            let transcription = transcriptionStart.duration(to: clock.now).timeInterval - audioLoading
            let processedAudioDuration = Double(availableSampleCount()) / rate - resumeStart
            continuation.yield(.finished(OpenCastTranscriptionResult(
                modelIdentifier: model.modelIdentifier,
                languageCode: request.languageCode,
                text: Self.joinedText(assembler.segments),
                segments: assembler.segments,
                timings: OpenCastTranscriptionTimings(
                    audioDuration: audio.audioDuration,
                    processedAudioDuration: processedAudioDuration,
                    modelLoading: modelLoading,
                    audioLoading: audioLoading,
                    transcription: transcription,
                    fullPipeline: pipelineStart.duration(to: clock.now).timeInterval,
                    realTimeFactor: transcription / processedAudioDuration,
                    decodingWindowCount: windowIndex - firstWindowIndex + 1
                )
            )))
        }
    }

    // Read each time a window could start, so a run falls to one window while the device is hot and returns to four.
    private nonisolated var windowsInHandLimit: Int {
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            1
        default:
            computeUnits == .cpuOnly ? 1 : Self.maximumWindowsInHand
        }
    }

    private func endRecognition() {
        recognitionsInFlight -= 1
        guard recognitionsInFlight == 0 else {
            return
        }
        let waiters = recognitionEndWaiters
        recognitionEndWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func decoder(for location: OpenCastWhisperModelLocation) async throws -> any ParakeetWindowDecoding {
        if let loadedDecoder, loadedDecoder.modelFolder == location.modelFolder {
            return loadedDecoder.decoder
        }
        loadedDecoder = nil
        let unloadCountBeforeLoad = unloadCount
        let decoder = try await loadDecoder(at: location)
        // An unload during the load must stick:
        //   run:      loadDecoder suspends
        //   unload(): loadedDecoder = nil
        //   run:      keeps its decoder; loadedDecoder stays nil
        if unloadCount == unloadCountBeforeLoad {
            loadedDecoder = (location.modelFolder, decoder)
        }
        return decoder
    }

    private func loadDecoder(at location: OpenCastWhisperModelLocation) async throws -> any ParakeetWindowDecoding {
        let gate = ParakeetDecoderLoadGate.shared
        try await gate.enter()
        defer { gate.leave() }
        return try await decoderLoader.loadDecoder(model: model, location: location, computeUnits: computeUnits)
    }

    /// The last window whose overlap with the one before ends the anchor tolerance before
    /// `resumeStart`: the later twin of a join's anchor can start that far past the overlap,
    /// and a run resumed in its window would keep it as well as the anchor.
    private static func firstWindowIndex(resumingAt resumeStart: TimeInterval, hopSeconds: Double) -> Int {
        let overlapSeconds = Double(overlapSampleCount) / Double(sampleRate)
        let index = (resumeStart - ParakeetWindowJoin.anchorTolerance - overlapSeconds) / hopSeconds
        return max(0, Int(index.rounded(.down)))
    }

    /// A window that cannot be cut or made is that window's failure, taken in window order like a failed prediction.
    private static func window(
        index: Int,
        origin: Int,
        sampleCount: Int,
        windowSampleCount: Int,
        samples: [Float],
        samplesStart: Int
    ) -> Result<ParakeetAudioWindow, any Error> {
        Result {
            let start = origin - samplesStart
            guard start >= 0, start < samples.count, sampleCount > 0 else {
                throw OpenCastTranscriptionError.emptyAudioClip(
                    clipStart: Double(origin) / Double(Self.sampleRate),
                    clipDuration: Double(sampleCount) / Double(Self.sampleRate)
                )
            }
            let copiedCount = min(samples.count - start, sampleCount, windowSampleCount)
            let windowSamples = try MLMultiArray(shape: [NSNumber(value: windowSampleCount)], dataType: .float32)
            windowSamples.withUnsafeMutableBufferPointer(ofType: Float.self) { pointer, _ in
                _ = pointer.update(fromContentsOf: samples[start..<(start + copiedCount)])
                pointer[copiedCount...].update(repeating: 0)
            }
            return ParakeetAudioWindow(index: index, samples: windowSamples, sampleCount: sampleCount)
        }
    }

    private static func joinedText(_ segments: [OpenCastTranscriptSegment]) -> String {
        segments.map(\.text).joined(separator: " ")
    }
}
