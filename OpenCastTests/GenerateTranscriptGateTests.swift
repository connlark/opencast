import Foundation
import OpenCastTranscription
import SwiftData
import Testing
import UIKit
@testable import OpenCast

@MainActor
@Suite("Generate transcript gate")
struct GenerateTranscriptGateTests {
    @Test(
        "Generate asks about Accurate only when it is selected, absent or under an operation, covers the show and the tap would start a run",
        arguments: [
            (TranscriptionModelChoice.accurateParakeet, AccurateModelOnDevice.absent, "en-US", false, GenerateTranscriptQuestion?.some(.downloadAccurate), 0),
            (.accurateParakeet, .installing, "en-US", false, .accurateStillDownloading, 0),
            (.accurateParakeet, .repairing, "en-US", false, .accurateStillDownloading, 0),
            (.accurateParakeet, .installed, "en-US", false, nil, 1),
            (.fastTinyEnglish, .absent, "en-US", false, nil, 1),
            (.accurateParakeet, .absent, "es-ES", false, nil, 1),
            (.accurateParakeet, .absent, "en-US", true, nil, 1),
        ]
    )
    func asksOnlyWhenAccurateIsSelectedAbsentAndCovered(
        choice: TranscriptionModelChoice,
        accurateModel: AccurateModelOnDevice,
        podcastLanguageCode: String,
        hasWhisperCheckpoint: Bool,
        expectedQuestion: GenerateTranscriptQuestion?,
        expectedTapCount: Int
    ) async throws {
        let fixture = try await makeFixture(
            installedModels: [.installed, .repairing].contains(accurateModel) ? [.whisperTiny, .parakeet] : [.whisperTiny],
            podcastLanguageCode: podcastLanguageCode
        )
        try fixture.appModel.transcriptionModels.setSelectedChoice(choice, modelContext: fixture.context)
        if hasWhisperCheckpoint {
            try fixture.seedInterruptedWhisperRun()
        }
        switch accurateModel {
        case .installing:
            #expect(fixture.appModel.transcriptionModels.install(.parakeet))
        case .repairing:
            #expect(fixture.appModel.transcriptionModels.repair(.parakeet))
        case .absent, .installed:
            break
        }
        let gate = GenerateTranscriptGate()
        var tapCount = 0

        gate.run(episode: fixture.episode, appModel: fixture.appModel) { _ in tapCount += 1 }

        #expect((gate.isAsking ? gate.pending?.question : nil) == expectedQuestion)
        #expect(tapCount == expectedTapCount)
    }

    @Test(
        "Each answer to Generate's question starts only what it names",
        arguments: [
            (GenerateTranscriptGate.Answer.downloadModel, true, [String]()),
            (.transcribeWithoutIt, false, ["openai_whisper-tiny.en"]),
            (.cancel, false, []),
        ]
    )
    func eachAnswerStartsOnlyWhatItNames(
        answer: GenerateTranscriptGate.Answer,
        expectedAccurateInstalled: Bool,
        expectedTranscribedModels: [String]
    ) async throws {
        let fixture = try await makeFixture(installedModels: [.whisperTiny], podcastLanguageCode: "en-US")
        let models = fixture.appModel.transcriptionModels
        try models.setSelectedChoice(.accurateParakeet, modelContext: fixture.context)
        let gate = GenerateTranscriptGate()
        gate.run(episode: fixture.episode, appModel: fixture.appModel) { episode in
            fixture.appModel.requestTranscript(for: episode, modelContext: fixture.context)
        }
        let pending = try #require(gate.pending)

        gate.answer(answer, to: pending, appModel: fixture.appModel)

        #expect(!gate.isAsking)
        #expect(await waitUntil {
            !models.isOperationRunning(for: .parakeet)
                && fixture.appModel.transcriptionRequests.request?.phase.isTerminal != false
        })
        #expect((models.state(for: .parakeet).installedSummary != nil) == expectedAccurateInstalled)
        #expect(fixture.transcriber.requests.map(\.modelIdentifier) == expectedTranscribedModels)
    }

    @Test(
        "Generate's Accurate run is refused in the background with no card and admitted while the app is inactive",
        arguments: [
            (UIApplication.State.background, EpisodeTranscriptionRequestPhase.interrupted, [String]()),
            (.inactive, .completed, ["parakeet-tdt-0.6b-v2"]),
        ]
    )
    func accurateRunFollowsTheApplicationState(
        state: UIApplication.State,
        expectedPhase: EpisodeTranscriptionRequestPhase,
        expectedTranscribedModels: [String]
    ) async throws {
        let fixture = try await makeFixture(installedModels: [.whisperTiny, .parakeet], podcastLanguageCode: "en-US")
        try fixture.appModel.transcriptionModels.setSelectedChoice(.accurateParakeet, modelContext: fixture.context)
        fixture.appModel.applicationState = { state }

        fixture.appModel.requestTranscript(for: fixture.episode, modelContext: fixture.context)

        #expect(await waitUntil { fixture.appModel.transcriptionRequests.request?.phase.isTerminal == true })
        #expect(fixture.appModel.transcriptionRequests.request?.phase == expectedPhase)
        #expect(fixture.transcriber.requests.map(\.modelIdentifier) == expectedTranscribedModels)
    }

    @MainActor
    private struct Fixture {
        let appModel: OpenCastAppModel
        let context: ModelContext
        let episode: EpisodeListItemSnapshot
        let transcriber: EpisodeTranscriptionRequestTestTranscriber
        let transcriptFiles: EpisodeTranscriptFileStore

        /// An interrupted tiny run with a checkpoint and its partial document.
        func seedInterruptedWhisperRun() throws {
            let tiny = DownloadableTranscriptionModel.whisperTiny
            let relativePath = "\(episode.episodeID)-partial.json"
            let segment = OpenCastTranscriptSegment(
                id: 0,
                start: 0,
                end: 12,
                text: "Saved checkpoint",
                avgLogProbability: -0.1,
                noSpeechProbability: 0.01
            )
            try transcriptFiles.write(EpisodeTranscriptDocument(
                schemaVersion: 1,
                episodeID: episode.episodeID,
                podcastID: episode.podcastID,
                sourceAudioURL: episode.audioURL ?? "",
                sourceFileByteCount: 12,
                sourceFileSHA256: String(repeating: "a", count: 64),
                modelIdentifier: tiny.modelIdentifier,
                modelVersion: tiny.version,
                modelTreeSHA256: String(repeating: "b", count: 64),
                languageCode: "en",
                audioDuration: 60,
                checkpoints: [
                    EpisodeTranscriptCheckpoint(id: 1, completedDuration: 12, segmentCount: 1, createdAt: .now),
                ],
                segments: [segment],
                text: segment.text,
                timings: EpisodeTranscriptTimings(),
                createdAt: .now,
                updatedAt: .now
            ), relativePath: relativePath)
            context.insert(EpisodeTranscriptRecord(
                episodeID: episode.episodeID,
                podcastID: episode.podcastID,
                sourceAudioURL: episode.audioURL ?? "",
                sourceFileByteCount: 12,
                sourceFileSHA256: String(repeating: "a", count: 64),
                modelIdentifier: tiny.modelIdentifier,
                modelVersion: tiny.version,
                modelTreeSHA256: String(repeating: "b", count: 64),
                state: .interrupted,
                audioDuration: 60,
                completedDuration: 12,
                checkpointCount: 1,
                transcriptRelativePath: relativePath
            ))
            try context.save()
            appModel.transcriptions.load(modelContext: context)
        }
    }

    private func makeFixture(
        installedModels: Set<DownloadableTranscriptionModel>,
        podcastLanguageCode: String
    ) async throws -> Fixture {
        let context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "OpenCastGenerateTranscriptGateTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let downloadFiles = EpisodeDownloadFileStore(baseDirectory: directory)
        try downloadFiles.prepareDownloadsDirectory()
        let episodeID = UUID().uuidString
        let episode = EpisodeListItemSnapshot.fixture(
            episodeID: episodeID,
            title: "Generate Gate",
            audioURL: "https://example.com/\(episodeID).mp3",
            guid: episodeID
        )
        let sourceURL = try #require(URL(string: episode.audioURL ?? ""))
        let downloadPath = downloadFiles.relativePath(episodeID: episodeID, sourceAudioURL: sourceURL)
        let audio = Data("generate gate audio".utf8)
        try audio.write(to: downloadFiles.fileURL(relativePath: downloadPath))
        context.insert(EpisodeDownloadRecord(
            episodeID: episodeID,
            podcastID: episode.podcastID,
            sourceAudioURL: sourceURL.absoluteString,
            localRelativePath: downloadPath,
            state: .completed,
            bytesReceived: Int64(audio.count),
            bytesExpected: Int64(audio.count)
        ))
        try context.save()

        let downloads = DownloadStore(fileStore: downloadFiles)
        await downloads.load(modelContext: context)
        let transcriber = EpisodeTranscriptionRequestTestTranscriber { request, _ in
            completedStream(for: request)
        }
        let transcriptFiles = EpisodeTranscriptFileStore(baseDirectory: directory)
        let library = LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory())
        library.podcastCacheByFeedURL[episode.podcastID] = PodcastCacheSnapshot(
            feedURL: episode.podcastID,
            title: "Generate Gate Show",
            author: nil,
            summary: nil,
            websiteURL: nil,
            artworkURL: nil,
            updatedAt: .now,
            languageCode: podcastLanguageCode
        )
        let models = TranscriptionModelStore(
            installer: OpenCastUITestTranscriptionModelInstaller(installedModels: installedModels)
        )
        models.loadLocalStatus()
        let appModel = OpenCastAppModel(
            library: library,
            downloads: downloads,
            transcriptionModels: models,
            appleSpeechAssets: AppleSpeechAssetStore(
                provider: FakeAppleSpeechAssetProvider(),
                userDefaults: UserDefaults(suiteName: "generate-gate-\(UUID().uuidString)") ?? .standard
            ),
            transcriptions: EpisodeTranscriptionStore(transcriber: transcriber, fileStore: transcriptFiles),
            transcriptGenerationBackgroundSession: EpisodeTranscriptGenerationBackgroundSession(
                scheduler: FakeAdFreePassContinuedTaskScheduler()
            ),
            allowsAutomaticFeedRefresh: false
        )
        return Fixture(
            appModel: appModel,
            context: context,
            episode: episode,
            transcriber: transcriber,
            transcriptFiles: transcriptFiles
        )
    }
}

enum AccurateModelOnDevice: Sendable {
    case absent
    case installing
    case installed
    case repairing
}

@MainActor
private func completedStream(
    for request: EpisodeTranscriptionRunRequest
) -> AsyncThrowingStream<EpisodeTranscriptionRunEvent, Error> {
    AsyncThrowingStream { continuation in
        let segment = OpenCastTranscriptSegment(
            id: 0,
            start: 0,
            end: 2,
            text: "Generated transcript",
            avgLogProbability: -0.1,
            noSpeechProbability: 0.01
        )
        continuation.yield(.finished(OpenCastTranscriptionResult(
            modelIdentifier: request.modelIdentifier,
            languageCode: request.languageCode,
            text: segment.text,
            segments: [segment],
            timings: OpenCastTranscriptionTimings(
                audioDuration: 60,
                modelLoading: 0,
                audioLoading: 0,
                transcription: 1,
                fullPipeline: 1,
                realTimeFactor: 0.02,
                decodingFallbackCount: 0,
                decodingFallback: 0,
                decodingWindowCount: 1
            )
        )))
        continuation.finish()
    }
}
