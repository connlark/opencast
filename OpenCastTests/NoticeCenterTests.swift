import Foundation
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Notice center")
struct NoticeCenterTests {
    private let scene = UUID()

    @Test("A second rule's notice waits 24 hours after the first one's")
    func oneNoticeADay() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first", "second"])

        await world.evaluate(center)
        #expect(center.current?.id == "first")
        try await timeOut(center, in: world)

        world.advance(86_000)
        await world.evaluate(center)
        #expect(center.current == nil)

        world.advance(1_000)
        await world.evaluate(center)
        #expect(center.current?.id == "second")
    }

    @Test("A notice seen again a day later holds off the next one for 24 hours from then")
    func dailyCapCountsFromTheLastReturn() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first", "second"])
        await world.evaluate(center)
        show(center, in: world)
        hide(center, in: world)

        world.advance(90_000)
        show(center, in: world)
        hide(center, in: world)
        #expect(center.setShowsTips(false, modelContext: world.context))
        #expect(center.setShowsTips(true, modelContext: world.context))
        await world.evaluate(center)
        #expect(center.current == nil)

        world.advance(86_400)
        await world.evaluate(center)
        #expect(center.current?.id == "second")
    }

    @Test("A notice that timed out returns once, a week later, and never a third time")
    func twoTimedOutShowings() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first"])
        await world.evaluate(center)
        try await timeOut(center, in: world)

        world.advance(600_000)
        await world.evaluate(center)
        #expect(center.current == nil)

        world.advance(10_000)
        await world.evaluate(center)
        #expect(center.current?.id == "first")
        try await timeOut(center, in: world)

        world.advance(6_000_000)
        await world.evaluate(center)
        #expect(center.current == nil)
    }

    @Test("A notice the listener dismissed or acted on never returns", arguments: [NoticeEnding.dismissed, .acted])
    func endedByTheListener(ending: NoticeEnding) async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first"])
        await world.evaluate(center)
        show(center, in: world)

        if ending == .dismissed {
            center.dismiss(modelContext: world.context)
        } else {
            #expect(center.act(ruleID: "first", modelContext: world.context) == .openSettings(.transcription, highlight: .accurateModel))
        }
        #expect(center.current == nil)
        #expect(center.kept.map(\.ending) == [ending])

        world.advance(6_000_000)
        let relaunched = world.makeCenter(ruleIDs: ["first"])
        await world.evaluate(relaunched)
        #expect(relaunched.current == nil)
    }

    @Test("A timed-out notice acted on from the kept list with Show Tips off stays retired once tips are on again")
    func actingFromTheKeptListRetiresTheRule() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first"])
        await world.evaluate(center)
        try await timeOut(center, in: world)
        #expect(center.setShowsTips(false, modelContext: world.context))

        #expect(center.act(ruleID: "first", modelContext: world.context) == .openSettings(.transcription, highlight: .accurateModel))
        #expect(center.kept.map(\.ending) == [.acted])

        #expect(center.setShowsTips(true, modelContext: world.context))
        world.advance(1_000_000)
        await world.evaluate(center)
        #expect(center.current == nil)
    }

    @Test("Nothing shows in the 24 hours after onboarding")
    func firstDayIsQuiet() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first"])
        world.onboardingCompletedAt = Date(timeIntervalSinceReferenceDate: 800_000_000)

        world.advance(86_399)
        await world.evaluate(center)
        #expect(center.current == nil)

        world.advance(1)
        await world.evaluate(center)
        #expect(center.current?.id == "first")
    }

    @Test("Nothing shows with Show Tips off, on this launch or the next")
    func showTipsOff() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first"])
        #expect(center.setShowsTips(false, modelContext: world.context))

        await world.evaluate(center)
        #expect(center.current == nil)

        let relaunched = world.makeCenter(ruleIDs: ["first"])
        await world.evaluate(relaunched)
        #expect(relaunched.current == nil)
    }

    @Test("Turning Show Tips off while a rule reads free space publishes nothing")
    func showTipsOffDuringEvaluation() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first"])
        let volume = AsyncTestGate()
        var isReadingVolume = false
        let evaluation = Task {
            await world.evaluate(center) {
                isReadingVolume = true
                await volume.wait()
                return 1_000_000_000
            }
        }
        try #require(await waitUntil { isReadingVolume })

        #expect(center.setShowsTips(false, modelContext: world.context))
        await volume.release()
        await evaluation.value

        #expect(center.current == nil)
    }

    @Test("A notice leaves as timed out after 12 seconds on screen")
    func timesOut() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first"])
        await world.evaluate(center)

        show(center, in: world)
        try #require(await waitUntil { world.sleeps == [.seconds(12)] })
        #expect(center.current?.id == "first")
        world.finishSleep()

        #expect(await waitUntil { center.current == nil })
        #expect(center.kept.map(\.ending) == [.timedOut])
    }

    @Test("Time off screen or held does not count", arguments: [
        (isOnScreen: false, isHeld: false, pausedAfter: 4.0, timeLeft: Duration.seconds(8)),
        (isOnScreen: true, isHeld: true, pausedAfter: 11.0, timeLeft: Duration.seconds(1)),
    ])
    func pausedTimeDoesNotCount(isOnScreen: Bool, isHeld: Bool, pausedAfter: TimeInterval, timeLeft: Duration) async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first"])
        await world.evaluate(center)
        show(center, in: world)
        try #require(await waitUntil { world.sleeps.count == 1 })

        world.advance(pausedAfter)
        center.update(scene: scene, isOnScreen: isOnScreen, isHeld: isHeld, modelContext: world.context)
        world.advance(60)
        #expect(center.current?.id == "first")
        show(center, in: world)

        try #require(await waitUntil { world.sleeps.count == 2 })
        #expect(world.sleeps == [.seconds(12), timeLeft])
        center.dismiss(modelContext: world.context)
    }

    @Test("A stored value that cannot be read keeps the gate shut for the rest of the process", arguments: [
        (key: "notices.outcomes", unreadable: "not json", readable: "[]"),
        (key: "notices.showTips", unreadable: "not a Boolean", readable: "true"),
    ])
    func failedRead(key: String, unreadable: String, readable: String) async throws {
        let world = try NoticeWorld()
        try world.store(unreadable, forKey: key)
        let center = world.makeCenter(ruleIDs: ["first"])

        await world.evaluate(center)
        #expect(center.current == nil)

        try world.store(readable, forKey: key)
        await world.evaluate(center)
        #expect(center.current == nil)
    }

    @Test("After a failed outcome write nothing shows until a retry saves it")
    func failedWrite() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first", "second"])
        await world.evaluate(center)
        show(center, in: world)
        world.failsSaves = true
        center.dismiss(modelContext: world.context)
        world.advance(100_000)

        await world.evaluate(center)
        #expect(center.current == nil)

        world.failsSaves = false
        await world.evaluate(center)
        #expect(center.current?.id == "second")
        let relaunched = world.makeCenter(ruleIDs: ["first"])
        relaunched.loadKept(modelContext: world.context)
        #expect(relaunched.kept.map(\.ending) == [.dismissed])
    }

    @Test("A showing the last process left open is kept as timed out when it was last shown")
    func interruptedShowing() throws {
        let world = try NoticeWorld()
        try world.store("""
        [{"id":"first","kind":"tip","symbol":"star","title":"T","summary":"S","body":"B","primaryTitle":"P","showings":1,"lastShownAt":799000000}]
        """, forKey: "notices.outcomes")
        let center = world.makeCenter(ruleIDs: ["first"])

        center.loadKept(modelContext: world.context)

        #expect(center.kept.map(\.ending) == [.timedOut])
        #expect(center.kept.map(\.endedAt) == [Date(timeIntervalSinceReferenceDate: 799_000_000)])
    }

    @Test("Opening the kept list leaves a live, paused notice alone")
    func loadKeptKeepsTheLiveNotice() async throws {
        let world = try NoticeWorld()
        let center = world.makeCenter(ruleIDs: ["first"])
        await world.evaluate(center)
        center.update(scene: scene, isOnScreen: true, isHeld: true, modelContext: world.context)

        center.loadKept(modelContext: world.context)

        #expect(center.current?.id == "first")
        #expect(center.kept.isEmpty)
    }

    @Test("Stored outcomes keep their format")
    func persistedFormat() throws {
        let world = try NoticeWorld()
        try world.store("""
        [{"id":"accurate-model-tip","kind":"headsUp","symbol":"waveform","title":"Sharper transcripts","summary":"Short","body":"Long","primaryTitle":"Switch","showings":2,"lastShownAt":799000000,"ending":"timedOut","endedAt":799000012}]
        """, forKey: "notices.outcomes")
        let center = world.makeCenter(ruleIDs: [])

        center.loadKept(modelContext: world.context)

        #expect(center.kept == [NoticeOutcome(
            id: "accurate-model-tip",
            kind: .headsUp,
            symbol: "waveform",
            title: "Sharper transcripts",
            summary: "Short",
            body: "Long",
            primaryTitle: "Switch",
            showings: 2,
            lastShownAt: Date(timeIntervalSinceReferenceDate: 799_000_000),
            ending: .timedOut,
            endedAt: Date(timeIntervalSinceReferenceDate: 799_000_012)
        )])
    }

    private func show(_ center: NoticeCenter, in world: NoticeWorld) {
        center.update(scene: scene, isOnScreen: true, isHeld: false, modelContext: world.context)
    }

    private func hide(_ center: NoticeCenter, in world: NoticeWorld) {
        center.update(scene: scene, isOnScreen: false, isHeld: false, modelContext: world.context)
    }

    private func timeOut(_ center: NoticeCenter, in world: NoticeWorld) async throws {
        show(center, in: world)
        try #require(await waitUntil { world.isSleeping })
        world.finishSleep()
        #expect(await waitUntil { center.current == nil })
    }
}

@MainActor
private final class NoticeWorld {
    let context: ModelContext
    var onboardingCompletedAt = Date(timeIntervalSinceReferenceDate: 700_000_000)
    var failsSaves = false
    private(set) var sleeps: [Duration] = []
    private var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private var sleeper: AsyncStream<Void>.Continuation?

    init() throws {
        context = ModelContext(try OpenCastModelContainerFactory.make(inMemory: true))
    }

    var isSleeping: Bool {
        sleeper != nil
    }

    func advance(_ seconds: TimeInterval) {
        now.addTimeInterval(seconds)
    }

    func finishSleep() {
        sleeper?.yield()
        sleeper = nil
    }

    func store(_ value: String, forKey key: String) throws {
        try LocalPreferenceRecord.upsert(key: key, value: value, modelContext: context)
        try context.save()
    }

    func makeCenter(ruleIDs: [String]) -> NoticeCenter {
        let center = NoticeCenter(
            rules: ruleIDs.map(FreeSpaceNoticeRule.init),
            store: NoticeOutcomeStore { [self] context in
                if failsSaves {
                    throw CocoaError(.fileWriteUnknown)
                }
                try context.save()
            },
            now: { [self] in now },
            sleep: { [self] duration in try await sleep(for: duration) }
        )
        center.load(modelContext: context)
        return center
    }

    func evaluate(_ center: NoticeCenter, freeSpace: @escaping () async -> Int64? = { 1_000_000_000 }) async {
        await center.evaluate(
            quiet: {
                NoticeQuietFacts(
                    onboardingCompletedAt: onboardingCompletedAt,
                    isNowPlayingPresented: false,
                    isParakeetToastPresented: false,
                    hasKeyRequiredRequest: false,
                    isLibraryIdle: true
                )
            },
            signals: {
                NoticeSignals(
                    now: now,
                    transcriptionChoice: .fastTinyEnglish,
                    prefersAppleSpeech: false,
                    isAccurateInstalled: false,
                    isAccurateOperationRunning: false,
                    transcripts: [],
                    freeSpace: freeSpace
                )
            },
            modelContext: context
        )
    }

    private func sleep(for duration: Duration) async throws {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        sleeper = continuation
        sleeps.append(duration)
        for await _ in stream {
            return
        }
        throw CancellationError()
    }
}

private struct FreeSpaceNoticeRule: NoticeRule {
    let id: String
    let action = NoticeAction.openSettings(.transcription, highlight: .accurateModel)

    func notice(from signals: NoticeSignals) async -> Notice? {
        guard await signals.freeSpace() != nil else {
            return nil
        }
        return Notice(
            id: id,
            kind: .tip,
            symbol: "star",
            title: "Title",
            summary: "Summary",
            body: "Body",
            primaryTitle: "Open",
            action: action
        )
    }
}
