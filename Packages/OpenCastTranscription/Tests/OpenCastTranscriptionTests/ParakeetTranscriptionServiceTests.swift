import CoreML
import Foundation
@testable import OpenCastTranscription
import Synchronization
import Testing
@preconcurrency import WhisperKit

@Suite("Parakeet transcription service")
struct ParakeetTranscriptionServiceTests {
    struct ResumeCase: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var tokensByWindow: [Int: [ParakeetToken]]
        var checkpointCompletedDuration: TimeInterval
    }

    static let resumeCases = [
        ResumeCase(
            testDescription: "inside an overlap",
            tokensByWindow: [
                0: [
                    token("▁one", 1, 1.25), token("▁two", 1.5, 1.75), token("▁three.", 2, 2.25),
                    token("▁four", 13, 13.25), token("▁five", 13.5, 13.75), token("▁six", 14, 14.25)
                ],
                1: [
                    token("▁four", 1.125, 1.375), token("▁five", 1.5, 1.75), token("▁six", 2, 2.25),
                    token("▁seven", 8, 8.25)
                ]
            ],
            checkpointCompletedDuration: 13
        ),
        ResumeCase(
            testDescription: "outside an overlap",
            tokensByWindow: [
                0: [token("▁four", 13, 13.25), token("▁five", 13.5, 13.75), token("▁six.", 14, 14.25)],
                1: [
                    token("▁four", 1, 1.25), token("▁five", 1.625, 1.875), token("▁six.", 2.125, 2.375),
                    token("▁seven", 6, 6.25), token("▁eight", 6.5, 6.75)
                ]
            ],
            checkpointCompletedDuration: 18
        ),
        ResumeCase(
            testDescription: "two words on one frame just past an overlap",
            tokensByWindow: [
                0: [token("▁so.", 14.9375, 14.96875)],
                1: [
                    token("▁so", 3.125, 3.25), token("▁then", 3.125, 3.375), token("▁we", 3.5, 3.75),
                    token("▁go.", 4, 4.25)
                ]
            ],
            checkpointCompletedDuration: 15.125
        ),
        ResumeCase(
            testDescription: "a word the later window times before the join's anchor",
            tokensByWindow: [
                0: [token("▁Stop.", 11.2, 11.5), token("▁go", 13.6, 13.75)],
                1: [token("▁go", 1.44, 1.52), token("▁now", 1.52, 1.75)]
            ],
            checkpointCompletedDuration: 13.6
        ),
        ResumeCase(
            testDescription: "two words the later window times before the join's anchor",
            tokensByWindow: [
                0: [token("▁Stop.", 11.2, 11.5), token("▁go", 13.6, 13.75)],
                1: [token("▁go", 1.44, 1.52), token("▁now", 1.52, 1.56), token("▁please", 1.56, 1.75)]
            ],
            checkpointCompletedDuration: 13.6
        )
    ]

    static let audio = (0..<600_000).map(Float.init)

    @Test("A join keeps each word once and whole")
    func joinKeepsEachWordOnceAndWhole() async throws {
        let run = try await transcribe(seconds: 27, tokensByWindow: [
            0: [
                Self.token("▁so", 11, 11.25),
                Self.token("▁we", 12.5, 12.75),
                Self.token("▁hear", 13.5, 13.75),
                Self.token("▁every", 14.75, 15)
            ],
            1: [
                Self.token("▁we", 0.625, 0.875),
                Self.token("▁hear", 1.625, 1.875),
                Self.token("▁every", 2.75, 3),
                Self.token("thing", 3, 3.25),
                Self.token("▁now", 4, 4.25)
            ]
        ])

        let words = run.result.segments.flatMap { $0.words ?? [] }
        #expect(words.map(\.text) == ["so", "we", "hear", "everything", "now"])
        #expect(words.map(\.start) == [11, 12.5, 13.5, 14.75, 16])
    }

    @Test(
        "A join pairs the overlap's words in order and cuts at the pair nearest the middle, so each word comes out once",
        arguments: [
            (
                [token("▁go", 13.375, 13.5), token("▁go", 13.5, 13.625)],
                [token("▁go", 1.375, 1.5), token("▁go", 1.5, 1.625), token("▁on", 2, 2.25)],
                ["go", "go", "on"]
            ),
            (
                [token("▁we", 12.5, 12.75), token("▁go", 13.52, 13.6), token("▁go", 13.68, 13.76)],
                [token("▁we", 0.5, 0.75), token("▁go", 1.36, 1.44), token("▁go", 1.52, 1.6), token("▁on", 2, 2.25)],
                ["we", "go", "go", "on"]
            ),
            (
                [token("▁go", 13.52, 13.6), token("▁go", 13.68, 13.76)],
                [token("▁go", 1.36, 1.44), token("▁go", 1.52, 1.6), token("▁on", 2, 2.25)],
                ["go", "go", "on"]
            ),
            (
                [
                    token("▁we", 12.48, 12.72), token("▁we", 12.8, 13), token("▁must", 13.04, 13.44),
                    token("▁go", 13.52, 13.6), token("▁go", 13.68, 13.76)
                ],
                [token("▁we", 0.64, 0.76), token("▁we", 0.8, 1), token("▁go", 1.52, 1.6), token("▁go", 1.68, 1.76)],
                ["we", "we", "must", "go", "go"]
            ),
            (
                [token("▁we", 12.48, 12.56), token("▁must", 13.04, 13.12), token("▁go", 13.44, 13.52), token("▁go", 13.76, 13.84)],
                [token("▁we", 0.48, 0.56), token("▁go", 1.6, 1.68), token("▁go", 1.76, 1.84)],
                ["we", "must", "go", "go"]
            ),
            (
                [token("▁go", 12.16, 12.24), token("▁go", 12.32, 12.4)],
                [token("▁go", 0, 0.08), token("▁go", 0.16, 0.24)],
                ["go", "go"]
            ),
        ] as [([ParakeetToken], [ParakeetToken], [String])]
    )
    func joinPairsTheOverlapsWordsInOrder(
        earlierWindow: [ParakeetToken],
        laterWindow: [ParakeetToken],
        texts: [String]
    ) async throws {
        let run = try await transcribe(seconds: 27, tokensByWindow: [0: earlierWindow, 1: laterWindow])

        #expect(run.result.segments.flatMap { $0.words ?? [] }.map(\.text) == texts)
    }

    @Test(
        "A word the later window times before the join's anchor takes the anchor's start and ends no earlier",
        arguments: zip(
            [
                [token("▁go", 1.44, 1.52), token("▁now", 1.52, 1.75)],
                [token("▁go", 1.44, 1.52), token("▁now", 1.52, 1.56), token("▁please", 1.56, 1.75)]
            ],
            [
                [word("Stop.", 11.2, 11.5), word("go", 13.6, 13.6), word("now", 13.6, 13.75)],
                [word("Stop.", 11.2, 11.5), word("go", 13.6, 13.6), word("now", 13.6, 13.6), word("please", 13.6, 13.75)]
            ]
        )
    )
    func wordTimedBeforeTheAnchorTakesItsStart(laterWindow: [ParakeetToken], words: [OpenCastTranscriptWord]) async throws {
        let run = try await transcribe(seconds: 27, tokensByWindow: [
            0: [Self.token("▁Stop.", 11.2, 11.5), Self.token("▁go", 13.6, 13.75)],
            1: laterWindow
        ])

        #expect(run.result.segments.flatMap { $0.words ?? [] } == words)
    }

    @Test("A word ends by the next word's start and keeps its own start")
    func wordEndsByNextWordStart() async throws {
        let run = try await transcribe(seconds: 5, tokensByWindow: [
            0: [
                Self.token("▁a", 1, 1.25),
                Self.token("▁cat", 1, 1.5),
                Self.token("▁the", 3, 3.5),
                Self.token("▁end", 3.25, 3.75)
            ]
        ])

        let words = run.result.segments.flatMap { $0.words ?? [] }
        #expect(words.map(\.start) == [1, 1, 3, 3.25])
        #expect(words.map(\.end) == [1, 1.5, 3.25, 3.75])
    }

    @Test("A run resumed at a checkpoint emits the uninterrupted run's segments from there on", arguments: ParakeetTranscriptionServiceTests.resumeCases)
    func resumedRunEmitsTheRestOfTheUninterruptedRun(_ resumeCase: ResumeCase) async throws {
        let uninterrupted = try await transcribe(seconds: 27, tokensByWindow: resumeCase.tokensByWindow)
        let checkpoint = try #require(uninterrupted.checkpoints.first)
        try #require(checkpoint.completedDuration == resumeCase.checkpointCompletedDuration)

        let resumed = try await transcribe(
            seconds: 27,
            tokensByWindow: resumeCase.tokensByWindow,
            resumeStart: checkpoint.completedDuration
        )

        #expect(checkpoint.segments.allSatisfy { $0.end <= checkpoint.completedDuration })
        #expect(
            Self.withoutIDs(resumed.result.segments)
                == Self.withoutIDs(Array(uninterrupted.result.segments.dropFirst(checkpoint.segments.count)))
        )
    }

    @Test("Checkpoints hold every closed segment and come at least 60 s of audio apart")
    func checkpointsAreCumulativeAndSixtySecondsApart() async throws {
        let run = try await transcribe(seconds: 150, tokensByWindow: Self.windowsHearingASentenceEveryFiveSeconds(seconds: 150))

        #expect(run.checkpoints.map(\.completedDuration) == [5.5, 65.5, 125.5])
        #expect(run.checkpoints.map(\.segments.count) == [1, 13, 25])
        #expect(run.checkpoints.allSatisfy { $0.segments == Array(run.result.segments.prefix($0.segments.count)) })
    }

    @Test(
        "Parakeet v2 transcribes a show whose language code is English in any form",
        arguments: zip(["en", "en-US", "EN-gb", "en_AU", "es", "es-US", ""], [true, true, true, true, false, false, false])
    )
    func v2TranscribesEnglish(languageCode: String, transcribes: Bool) {
        #expect(OpenCastParakeetModel.v2.transcribes(languageCode: languageCode) == transcribes)
    }

    private struct Run {
        var events: [OpenCastLongFormTranscriptionEvent]
        var checkpoints: [OpenCastLongFormTranscriptionCheckpoint]
        var result: OpenCastTranscriptionResult
    }

    @Test("A prepare keeps nothing loaded, so the run after it loads the decoder again")
    func prepareKeepsNothingLoaded() async throws {
        let loads = ParakeetDecoderLoadRecord()
        let service = Self.service(decoderLoader: RecordingParakeetWindowDecoderLoader(name: "service", record: loads))

        try await service.prepare()
        _ = try await transcribe(with: service)

        #expect(loads.started == ["service", "service"])
    }

    @Test(
        "Each service's load waits for the load before it to return, and one cancelled while it waits never starts",
        .timeLimit(.minutes(1))
    )
    func loadsWaitForTheLoadBeforeThem() async throws {
        let loads = ParakeetDecoderLoadRecord(heldName: "first")
        let first = Self.service(decoderLoader: RecordingParakeetWindowDecoderLoader(name: "first", record: loads))
        let cancelled = Self.service(decoderLoader: RecordingParakeetWindowDecoderLoader(name: "cancelled", record: loads))
        let second = Self.service(decoderLoader: RecordingParakeetWindowDecoderLoader(name: "second", record: loads))

        let firstPrepare = Task { try await first.prepare() }
        for await _ in loads.heldLoadStarted {
            break
        }
        let cancelledPrepare = Task { try await cancelled.prepare() }
        // Not `cancelledPrepare.value`, which would outwait the time limit's cancellation and keep
        // the gate held below for the rest of the run.
        let cancelledPrepareEnding = AsyncStream(Result<Void, any Error>.self) { ending in
            Task { ending.yield(await cancelledPrepare.result) }
        }
        let secondPrepare = Task { try await second.prepare() }
        for _ in 0..<100 {
            await Task.yield()
        }
        cancelledPrepare.cancel()
        let cancelledEnding = await cancelledPrepareEnding.first { _ in true }
        #expect(throws: CancellationError.self) {
            try cancelledEnding?.get()
        }
        #expect(loads.started == ["first"])

        loads.releaseHeldLoad()
        try await firstPrepare.value
        try await secondPrepare.value
        #expect(loads.started == ["first", "second"])
    }

    @Test(
        "Windows that finish out of order give the progress, checkpoints and transcript of windows recognised one at a time",
        .timeLimit(.minutes(1))
    )
    func windowsFinishingOutOfOrderGiveTheSameRun() async throws {
        let tokensByWindow = Self.windowsHearingASentenceEveryFiveSeconds(seconds: 150)
        let oneAtATime = try await transcribe(seconds: 150, tokensByWindow: tokensByWindow)
        let hold = ParakeetWindowHold(windowCount: 13)
        let service = Self.service(
            decoderLoader: ScriptedParakeetWindowDecoderLoader(tokensByWindow: tokensByWindow, hold: hold),
            seconds: 150,
            computeUnits: .all
        )

        async let run = transcribe(with: service)
        var started = hold.started.makeAsyncIterator()
        var ended = hold.ended.makeAsyncIterator()
        for windows in [[3, 2, 1, 0], [7, 6, 5, 4], [11, 10, 9, 8], [12]] {
            for _ in windows {
                _ = await started.next()
            }
            for window in windows {
                hold.finish(window)
                _ = await ended.next()
            }
        }

        let atOnce = try await run
        #expect(atOnce.events == oneAtATime.events)
        #expect(atOnce.result.segments == oneAtATime.result.segments)
    }

    @Test("With the first window held and the three after it finished, the decoder is not asked for a fifth", .timeLimit(.minutes(1)))
    func fifthWindowWaitsForTheFirstToBeJoined() async throws {
        let hold = ParakeetWindowHold(windowCount: 13)
        let service = Self.service(
            decoderLoader: ScriptedParakeetWindowDecoderLoader(tokensByWindow: [:], hold: hold),
            seconds: 150,
            computeUnits: .all
        )

        async let run = transcribe(with: service)
        var started = hold.started.makeAsyncIterator()
        var ended = hold.ended.makeAsyncIterator()
        for _ in 0..<4 {
            _ = await started.next()
        }
        for window in [1, 2, 3] {
            hold.finish(window)
            _ = await ended.next()
        }
        for _ in 0..<100 {
            await Task.yield()
        }

        #expect(hold.windowsDecoding == [0])
        for window in 0..<13 {
            hold.finish(window)
        }
        _ = try await run
    }

    @Test("A later window fails, then an earlier one: the run ends with the earlier one's error after the windows before it are joined", .timeLimit(.minutes(1)))
    func earlierWindowsErrorEndsTheRun() async throws {
        let hold = ParakeetWindowHold(windowCount: 13)
        let service = Self.service(
            decoderLoader: ScriptedParakeetWindowDecoderLoader(
                tokensByWindow: Self.windowsHearingASentenceEveryFiveSeconds(seconds: 150),
                hold: hold
            ),
            seconds: 150,
            computeUnits: .all
        )

        async let failing: Void = {
            var started = hold.started.makeAsyncIterator()
            var ended = hold.ended.makeAsyncIterator()
            for _ in 0..<4 {
                _ = await started.next()
            }
            hold.fail(3, with: ParakeetTranscriptionError.modelMismatch("window 3"))
            _ = await ended.next()
            hold.fail(2, with: ParakeetTranscriptionError.modelMismatch("window 2"))
            _ = await ended.next()
            hold.finish(1)
            hold.finish(0)
        }()
        var checkpoints: [TimeInterval] = []
        await #expect(throws: ParakeetTranscriptionError.modelMismatch("window 2")) {
            try await Self.forEachEvent(of: service) { event in
                if case .checkpoint(let checkpoint) = event {
                    checkpoints.append(checkpoint.completedDuration)
                }
            }
        }
        await failing

        #expect(checkpoints == [5.5])
    }

    @Test("An unload during a run returns only after the run's windows have ended", .timeLimit(.minutes(1)))
    func unloadWaitsForTheRunsWindows() async throws {
        let hold = ParakeetWindowHold(windowCount: 4)
        let service = Self.service(
            decoderLoader: ScriptedParakeetWindowDecoderLoader(tokensByWindow: [:], hold: hold),
            seconds: 51,
            computeUnits: .all
        )
        let decodingWhenUnloaded = Mutex<Set<Int>?>(nil)
        let (unloaded, unloadedContinuation) = AsyncStream.makeStream(of: Void.self)

        async let run = transcribe(with: service)
        var started = hold.started.makeAsyncIterator()
        for _ in 0..<4 {
            _ = await started.next()
        }
        // Not a child the test awaits: an unload that never returns would then outwait the time limit.
        Task {
            await service.unload()
            decodingWhenUnloaded.withLock { $0 = hold.windowsDecoding }
            unloadedContinuation.finish()
        }
        for _ in 0..<100 {
            await Task.yield()
        }
        #expect(decodingWhenUnloaded.withLock { $0 } == nil)
        for window in 0..<4 {
            hold.finish(window)
        }
        _ = try await run
        for await _ in unloaded {}

        #expect(decodingWhenUnloaded.withLock { $0 } == [])
    }

    @Test(
        "Each window is given its samples of the audio wherever the chunks end",
        arguments: [
            ([0..<300_000, 300_000..<300_000, 300_000..<600_000], nil, [0..<240_000, 192_000..<432_000, 384_000..<600_000]),
            ([0..<432_000, 432_000..<600_000], nil, [0..<240_000, 192_000..<432_000, 384_000..<600_000]),
            ([0..<0, 0..<500_000, 500_000..<600_000], nil, [0..<240_000, 192_000..<432_000, 384_000..<600_000]),
            ([0..<600_000], nil, [0..<240_000, 192_000..<432_000, 384_000..<600_000]),
            ([0..<200_000, 200_000..<600_000], 30, [384_000..<600_000])
        ] as [([Range<Int>], TimeInterval?, [Range<Int>])]
    )
    func windowsAreGivenTheirSamplesWhereverTheChunksEnd(
        chunks: [Range<Int>],
        resumeStart: TimeInterval?,
        windows: [Range<Int>]
    ) async throws {
        let heard = ParakeetHeardAudio()
        let service = Self.service(
            decoderLoader: ScriptedParakeetWindowDecoderLoader(tokensByWindow: [:], heard: heard),
            audioLoader: ChunkedAudioLoader(chunks: chunks.map { .success(Array(Self.audio[$0])) })
        )

        _ = try await transcribe(with: service, resumeStart: resumeStart)

        #expect(heard.windows.map(\.sampleCount) == windows.map(\.count))
        #expect(heard.windows.allSatisfy { $0.samples.count == 240_000 })
        #expect(zip(heard.windows, windows).allSatisfy { window, place in
            window.samples.prefix(place.count).elementsEqual(Self.audio[place])
                && window.samples.dropFirst(place.count).allSatisfy { $0 == 0 }
        })
    }

    @Test("The first window is recognised before the loader is asked for a second chunk")
    func firstWindowIsRecognisedBeforeTheSecondChunk() async throws {
        let heard = ParakeetHeardAudio()
        let service = Self.service(
            decoderLoader: ScriptedParakeetWindowDecoderLoader(tokensByWindow: [:], heard: heard),
            audioLoader: ChunkedAudioLoader(
                chunks: [.success(Array(Self.audio[0..<256_000])), .success(Array(Self.audio[256_000..<432_000]))],
                heard: heard
            )
        )

        _ = try await transcribe(with: service)

        #expect(heard.events.prefix(3) == ["chunk", "window 0", "chunk"])
    }

    @Test("A chunk that fails after the first ends the run with its error, after the checkpoints of the windows joined before it")
    func chunkFailingAfterTheFirstEndsTheRun() async throws {
        let service = Self.service(
            decoderLoader: ScriptedParakeetWindowDecoderLoader(
                tokensByWindow: Self.windowsHearingASentenceEveryFiveSeconds(seconds: 150)
            ),
            audioLoader: ChunkedAudioLoader(chunks: [
                .success(Array(repeating: 0, count: 1_600_000)),
                .failure(WhisperError.loadAudioFailed("chunk 2"))
            ])
        )

        var checkpoints: [TimeInterval] = []
        await #expect(throws: WhisperError.loadAudioFailed("chunk 2")) {
            try await Self.forEachEvent(of: service) { event in
                if case .checkpoint(let checkpoint) = event {
                    checkpoints.append(checkpoint.completedDuration)
                }
            }
        }

        #expect(checkpoints == [5.5, 65.5])
    }

    @Test("An unload while the run waits for its first chunk returns only after the run has ended", .timeLimit(.minutes(1)))
    func unloadDuringTheFirstChunkWaitsForTheRun() async throws {
        let hold = ParakeetWindowHold(windowCount: 2)
        let service = Self.service(
            decoderLoader: ScriptedParakeetWindowDecoderLoader(tokensByWindow: [:]),
            audioLoader: ChunkedAudioLoader(chunks: [.success(Array(repeating: 0, count: 80_000))], hold: hold)
        )
        let decodingWhenUnloaded = Mutex<Set<Int>?>(nil)
        let (unloaded, unloadedContinuation) = AsyncStream.makeStream(of: Void.self)

        async let run = transcribe(with: service)
        var started = hold.started.makeAsyncIterator()
        _ = await started.next()
        // Not a child the test awaits: an unload that never returns would then outwait the time limit.
        Task {
            await service.unload()
            decodingWhenUnloaded.withLock { $0 = hold.windowsDecoding }
            unloadedContinuation.finish()
        }
        for _ in 0..<100 {
            await Task.yield()
        }
        #expect(decodingWhenUnloaded.withLock { $0 } == nil)
        hold.finish(0)
        hold.finish(1)
        _ = try await run
        for await _ in unloaded {}

        #expect(decodingWhenUnloaded.withLock { $0 } == [])
    }

    @Test("An audio whose chunks are all empty ends with an empty clip")
    func audioWhoseChunksAreAllEmptyIsAnEmptyClip() async throws {
        let service = Self.service(
            decoderLoader: ScriptedParakeetWindowDecoderLoader(tokensByWindow: [:]),
            audioLoader: ChunkedAudioLoader(chunks: [.success([]), .success([])])
        )

        await #expect(throws: OpenCastTranscriptionError.emptyAudioClip(clipStart: 0, clipDuration: 0)) {
            try await Self.forEachEvent(of: service) { _ in }
        }
    }

    private func transcribe(
        seconds: Int,
        tokensByWindow: [Int: [ParakeetToken]],
        resumeStart: TimeInterval? = nil
    ) async throws -> Run {
        try await transcribe(
            with: Self.service(
                decoderLoader: ScriptedParakeetWindowDecoderLoader(tokensByWindow: tokensByWindow),
                seconds: seconds
            ),
            resumeStart: resumeStart
        )
    }

    private func transcribe(with service: ParakeetTranscriptionService, resumeStart: TimeInterval? = nil) async throws -> Run {
        var events: [OpenCastLongFormTranscriptionEvent] = []
        var checkpoints: [OpenCastLongFormTranscriptionCheckpoint] = []
        var result: OpenCastTranscriptionResult?
        try await Self.forEachEvent(of: service, resumeStart: resumeStart) { event in
            switch event {
            case .progress:
                events.append(event)
            case .checkpoint(let checkpoint):
                events.append(event)
                checkpoints.append(checkpoint)
            case .finished(let finished):
                result = finished
            }
        }
        return Run(events: events, checkpoints: checkpoints, result: try #require(result))
    }

    private static func forEachEvent(
        of service: ParakeetTranscriptionService,
        resumeStart: TimeInterval? = nil,
        _ body: (OpenCastLongFormTranscriptionEvent) -> Void
    ) async throws {
        let audioURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension("wav")
        try Data("not audio".utf8).write(to: audioURL)
        defer {
            try? FileManager.default.removeItem(at: audioURL)
        }
        let request = OpenCastLongFormTranscriptionRequest(
            audioFileURL: audioURL,
            resumeStart: resumeStart,
            sourceAudioURL: "https://example.com/audio.mp3",
            sourceFileByteCount: 10,
            sourceFileSHA256: "source-sha",
            modelIdentifier: OpenCastParakeetModel.v2.modelIdentifier,
            modelVersion: OpenCastParakeetModel.v2.version,
            modelTreeSHA256: "tree-sha"
        )
        for try await event in service.transcribe(request) {
            body(event)
        }
    }

    private static func service(
        decoderLoader: some ParakeetWindowDecoderLoading,
        seconds: Int = 5,
        computeUnits: MLComputeUnits = .cpuOnly
    ) -> ParakeetTranscriptionService {
        service(
            decoderLoader: decoderLoader,
            audioLoader: ImmediateAudioLoader(samples: Array(repeating: 0, count: seconds * 16_000)),
            computeUnits: computeUnits
        )
    }

    private static func service(
        decoderLoader: some ParakeetWindowDecoderLoading,
        audioLoader: some OpenCastTranscriptionAudioLoading,
        computeUnits: MLComputeUnits = .cpuOnly
    ) -> ParakeetTranscriptionService {
        ParakeetTranscriptionService(
            model: .v2,
            modelLocator: RecordingModelLocator(modelIdentifier: OpenCastParakeetModel.v2.modelIdentifier),
            computeUnits: computeUnits,
            decoderLoader: decoderLoader,
            audioLoader: audioLoader
        )
    }

    private static func token(_ piece: String, _ start: TimeInterval, _ end: TimeInterval) -> ParakeetToken {
        ParakeetToken(piece: piece, start: start, end: end)
    }

    private static func word(_ text: String, _ start: TimeInterval, _ end: TimeInterval) -> OpenCastTranscriptWord {
        OpenCastTranscriptWord(start: start, end: end, text: text)
    }

    private static func withoutIDs(_ segments: [OpenCastTranscriptSegment]) -> [OpenCastTranscriptSegment] {
        segments.map { segment in
            var copy = segment
            copy.id = 0
            return copy
        }
    }

    private static func windowsHearingASentenceEveryFiveSeconds(seconds: Int) -> [Int: [ParakeetToken]] {
        let words = (0..<(seconds - 1)).map { second in
            token(second % 5 == 4 ? "▁w." : "▁w", Double(second) + 0.5, Double(second) + 0.75)
        }
        return Dictionary(uniqueKeysWithValues: (0...(seconds / 12)).map { window in
            let start = Double(window * 12)
            let heard = words
                .filter { $0.start >= start && $0.end <= start + 15 }
                .map { token($0.piece, $0.start - start, $0.end - start) }
            return (window, heard)
        })
    }
}
