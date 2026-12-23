import Foundation
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Notice center")
struct NoticeCenterTests {
    private let context: ModelContext

    init() throws {
        context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
    }

    @Test("A tip the listener dismissed or used never returns")
    func retiredTipStaysAway() async {
        let center = makeCenter()
        await evaluate(center)
        #expect(center.current?.id == "tip")

        center.retire(ruleID: "tip", modelContext: context)
        await evaluate(center)
        #expect(center.current == nil)

        let relaunched = makeCenter()
        await evaluate(relaunched)
        #expect(relaunched.current == nil)
    }

    @Test("Nothing shows in the 24 hours after onboarding", arguments: zip([800_086_399, 800_086_400], [nil, "tip"]))
    func firstDayIsQuiet(now: TimeInterval, shownID: String?) async {
        let center = makeCenter(now: now)

        await evaluate(center, onboardingCompletedAt: 800_000_000)

        #expect(center.current?.id == shownID)
    }

    @Test("Nothing shows with Show Tips off, on this launch or the next")
    func showTipsOff() async {
        let center = makeCenter()
        center.setShowsTips(false, modelContext: context)

        await evaluate(center)
        #expect(center.current == nil)

        let relaunched = makeCenter()
        await evaluate(relaunched)
        #expect(relaunched.current == nil)
    }

    @Test("Turning Show Tips off while a rule reads free space publishes nothing")
    func showTipsOffDuringEvaluation() async throws {
        let center = makeCenter()
        let volume = AsyncTestGate()
        var isReadingVolume = false
        let evaluation = Task {
            await evaluate(center) {
                isReadingVolume = true
                await volume.wait()
                return 1_000_000_000
            }
        }
        try #require(await waitUntil { isReadingVolume })

        center.setShowsTips(false, modelContext: context)
        await volume.release()
        await evaluation.value

        #expect(center.current == nil)
    }

    @Test("A rule in the stored list of retired rules stays away")
    func persistedFormat() async throws {
        try LocalPreferenceRecord.upsert(key: "notices.retiredRuleIDs", value: #"["tip"]"#, modelContext: context)
        try context.save()
        let center = makeCenter()

        await evaluate(center)

        #expect(center.current == nil)
    }

    private func makeCenter(now: TimeInterval = 800_000_000) -> NoticeCenter {
        let center = NoticeCenter(rules: [FreeSpaceNoticeRule()], now: { Date(timeIntervalSinceReferenceDate: now) })
        center.load(modelContext: context)
        return center
    }

    private func evaluate(
        _ center: NoticeCenter,
        onboardingCompletedAt: TimeInterval = 700_000_000,
        freeSpace: @escaping () async -> Int64? = { 1_000_000_000 }
    ) async {
        await center.evaluate(
            onboardingCompletedAt: { Date(timeIntervalSinceReferenceDate: onboardingCompletedAt) },
            isQuiet: { true },
            signals: {
                NoticeSignals(
                    now: Date(timeIntervalSinceReferenceDate: 800_000_000),
                    transcriptionChoice: .fastTinyEnglish,
                    prefersAppleSpeech: false,
                    isAccurateInstalled: false,
                    isAccurateOperationRunning: false,
                    transcripts: [],
                    freeSpace: freeSpace
                )
            }
        )
    }
}

private struct FreeSpaceNoticeRule: NoticeRule {
    let id = "tip"

    func notice(from signals: NoticeSignals) async -> Notice? {
        guard await signals.freeSpace() != nil else {
            return nil
        }
        return Notice(
            id: id,
            symbol: "star",
            title: "Title",
            summary: "Summary",
            body: "Body",
            primaryTitle: "Open",
            route: .transcription
        )
    }
}
