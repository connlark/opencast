import Foundation
import OpenCastTranscription
import Testing
@testable import OpenCast

@MainActor
@Suite("Parakeet model preparer")
struct ParakeetModelPreparerTests {
    struct Conditions: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var isInFront = true
        var selectedChoice = TranscriptionModelChoice.accurateParakeet
        var modelState = TranscriptionModelState.installed(OpenCastWhisperModelInstalledSummary(
            modelIdentifier: "parakeet-tdt-0.6b-v2",
            version: "20250925_464MB-v1",
            totalByteCount: 464,
            treeSHA256: "tree"
        ))
        var hasActiveJob = false
        var storedMarker = #"{"bundlePath":"/A/opencast.app","systemVersion":"Version 27.1","modelVersion":"20250925_464MB-v1"}"#
        var prepareCount: Int
    }

    nonisolated static let conditions = [
        Conditions(testDescription: "every condition holds after an earlier install", prepareCount: 1),
        Conditions(
            testDescription: "every condition holds with a repair available",
            modelState: .repairAvailable(OpenCastWhisperModelInstalledSummary(
                modelIdentifier: "parakeet-tdt-0.6b-v2",
                version: "20250925_464MB-v1",
                totalByteCount: 464,
                treeSHA256: "tree"
            )),
            prepareCount: 1
        ),
        Conditions(testDescription: "not in front", isInFront: false, prepareCount: 0),
        Conditions(testDescription: "Fast selected", selectedChoice: .fastTinyEnglish, prepareCount: 0),
        Conditions(testDescription: "a check under way", modelState: .checking, prepareCount: 0),
        Conditions(testDescription: "a transcription running", hasActiveJob: true, prepareCount: 0),
        Conditions(
            testDescription: "prepared by this install",
            storedMarker: #"{"bundlePath":"/B/opencast.app","systemVersion":"Version 27.1","modelVersion":"20250925_464MB-v1"}"#,
            prepareCount: 0
        ),
    ]

    @Test("Asked twice, the owner starts one prepare when every condition holds and none when one fails", arguments: conditions)
    func startsOnePrepareOnlyWhenEveryConditionHolds(_ conditions: Conditions) async throws {
        let markerURL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: markerURL) }
        try Data(conditions.storedMarker.utf8).write(to: markerURL)
        var prepareCount = 0
        weak var preparer: ParakeetModelPreparer?
        do {
            let owner = ParakeetModelPreparer(marker: Self.marker, markerURL: markerURL) {
                prepareCount += 1
            }
            owner.isInFront = conditions.isInFront

            owner.update(
                selectedChoice: conditions.selectedChoice,
                modelState: conditions.modelState,
                hasActiveJob: conditions.hasActiveJob
            )
            owner.update(
                selectedChoice: conditions.selectedChoice,
                modelState: conditions.modelState,
                hasActiveJob: conditions.hasActiveJob
            )
            preparer = owner
        }

        // Each task the owner starts holds it, so once it is gone no prepare is left to start.
        #expect(await waitUntil { preparer == nil })
        #expect(prepareCount == conditions.prepareCount)
    }

    enum Ending: Sendable {
        case completes
        case fails
        case isCancelledByLeaving
    }

    @Test(
        "After a prepare that completes, the next time in front starts none; after one that fails or is cancelled, it starts one",
        arguments: zip([Ending.completes, .fails, .isCancelledByLeaving], [1, 2, 2])
    )
    func nextTimeInFrontStartsAPrepareOnlyIfNoneCompleted(ending: Ending, prepareCount expectedCount: Int) async throws {
        let markerURL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: markerURL) }
        let installed = TranscriptionModelState.installed(OpenCastWhisperModelInstalledSummary(
            modelIdentifier: "parakeet-tdt-0.6b-v2",
            version: "20250925_464MB-v1",
            totalByteCount: 464,
            treeSHA256: "tree"
        ))
        var prepareCount = 0
        weak var preparer: ParakeetModelPreparer?
        do {
            let owner = ParakeetModelPreparer(marker: Self.marker, markerURL: markerURL) {
                prepareCount += 1
                switch (ending, prepareCount) {
                case (.fails, 1):
                    throw CocoaError(.fileReadCorruptFile)
                case (.isCancelledByLeaving, 1):
                    try await Task.sleep(for: .seconds(60))
                default:
                    return
                }
            }
            owner.isInFront = true
            owner.update(selectedChoice: .accurateParakeet, modelState: installed, hasActiveJob: false)
            try #require(await waitUntil { prepareCount == 1 })
            if ending == .isCancelledByLeaving {
                owner.isInFront = false
                owner.update(selectedChoice: .accurateParakeet, modelState: installed, hasActiveJob: false)
                owner.isInFront = true
            }

            #expect(await waitUntil {
                owner.update(selectedChoice: .accurateParakeet, modelState: installed, hasActiveJob: false)
                return owner.isPrepared
            })
            preparer = owner
        }

        #expect(await waitUntil { preparer == nil })
        #expect(prepareCount == expectedCount)
    }

    private static let marker = ParakeetModelPreparer.Marker(
        bundlePath: "/B/opencast.app",
        systemVersion: "Version 27.1",
        modelVersion: "20250925_464MB-v1"
    )
}
