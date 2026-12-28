import Foundation
import OpenCastCore
import OpenCastPlayback
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Automatic downloads of new episodes")
struct PodcastAutoDownloadCoordinatorTests {
    @Test("A default downloads after enrollment and scans only releases after scan opt-in on Wi-Fi")
    func inheritedDownloadsAndScansStartSeparately() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2])
        defer { fixture.tearDown() }
        let settings = fixture.settings
        let context = fixture.context
        try #require(settings.setDefaultKeepLimit(.three, modelContext: context))
        try #require(settings.setDefaultAutoDownload(since: AutoDownloadFixture.release(2), modelContext: context))
        await fixture.coordinator.runPass(modelContext: context)
        #expect(fixture.network.callCount == 0)

        fixture.network.path = AutoDownloadFixture.cellular
        try await fixture.publish(releaseDays: [1, 2, 3])
        await fixture.coordinator.runPass(modelContext: context)
        #expect(fixture.startedEpisodeIDs.isEmpty)
        try #require(settings.setDefaultDetectAds(since: AutoDownloadFixture.release(3), modelContext: context))
        settings.load(modelContext: context)
        try await fixture.publish(releaseDays: [1, 2, 3, 4, 5])
        try #require(fixture.downloads.startDownload(for: fixture.snapshot(4), modelContext: context))
        fixture.network.path = AutoDownloadFixture.wiFi
        await fixture.coordinator.runPass(modelContext: context)
        await fixture.coordinator.runPass(modelContext: context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(2), fixture.id(3), fixture.id(4)])
        #expect(settings.detectAdsPendingPodcastIDsByEpisodeID == [fixture.id(3): fixture.feedURL])
        #expect(fixture.watermark == AutoDownloadFixture.release(5))
    }

    @Test("A later subscription and a resubscription inherit automation only for subsequent releases")
    func subscriptionBoundsInheritedDownloads() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [], subscribes: false)
        defer { fixture.tearDown() }
        let model = fixture.makeAppModel()
        let context = fixture.context
        let show = fixture.feedURL
        try #require(fixture.settings.setDefaultKeepLimit(.two, modelContext: context))
        try #require(fixture.settings.setDefaultDetectAds(since: AutoDownloadFixture.release(1), modelContext: context))
        context.insert(SubscriptionRecord(feedURL: show, title: "Auto Show", subscribedAt: AutoDownloadFixture.release(3)))
        try context.save()
        try await fixture.publish(releaseDays: [2, 3, 4])
        await fixture.coordinator.runPass(modelContext: context)
        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])

        try #require(model.setAutoDownloadsNewEpisodes(false, forPodcastID: show, modelContext: context))
        #expect(fixture.settings.detectAdsPendingPodcastIDsByEpisodeID.isEmpty)
        try #require(await model.unsubscribe(feedURL: show, modelContext: context) == .removed(warning: nil))
        context.insert(SubscriptionRecord(feedURL: show, title: "Rejoined", subscribedAt: AutoDownloadFixture.release(6)))
        try context.save()
        await fixture.refresh(releaseDays: [2, 3, 4, 5, 6, 7])
        await fixture.coordinator.runPass(modelContext: context)
        #expect(fixture.startedEpisodeIDs == [fixture.id(5)])
        #expect(fixture.settings.detectAdsPendingPodcastIDsByEpisodeID == [fixture.id(5): show])
    }

    @Test("Pinning an active default or returning to it never enrolls the latest manual download")
    func changingInheritanceSkipsExistingDownloads() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        let model = fixture.makeAppModel()
        let context = fixture.context
        let show = fixture.feedURL
        try #require(model.setDefaultKeepLimit(.three, modelContext: context))
        try #require(fixture.downloads.startDownload(for: fixture.snapshot(2), modelContext: context))
        try #require(model.setDefaultDetectsAdsInNewEpisodes(true, modelContext: context))
        try #require(model.setDetectsAdsInNewEpisodes(true, forPodcastID: show, modelContext: context))
        try #require(model.setDefaultAutoDownloadsNewEpisodes(false, modelContext: context))
        #expect(fixture.settings.detectsAdsInNewEpisodes(forPodcastID: show))
        #expect(fixture.settings.detectAdsPendingPodcastIDsByEpisodeID.isEmpty)
        try #require(model.setAutoDownloadsNewEpisodes(false, forPodcastID: show, modelContext: context))
        try #require(model.setDefaultDetectsAdsInNewEpisodes(true, modelContext: context))
        #expect(!fixture.settings.autoDownloadsNewEpisodes(forPodcastID: show))
        try #require(model.setAutoDownloadsNewEpisodes(nil, forPodcastID: show, modelContext: context))
        try #require(model.setDetectsAdsInNewEpisodes(nil, forPodcastID: show, modelContext: context))
        await model.runAutoDownloadPass(modelContext: context)

        #expect(fixture.settings.detectsAdsInNewEpisodes(forPodcastID: show))
        #expect(fixture.settings.detectAdsPendingPodcastIDsByEpisodeID.isEmpty)
        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])
    }

    @Test("A cancelled automatic download cannot enroll a manual replacement in ad detection")
    func manualReplacementNeverInheritsMarker() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2])
        defer { fixture.tearDown() }
        let model = fixture.makeAppModel()
        let context = fixture.context
        try #require(model.setDefaultKeepLimit(.one, modelContext: context))
        try #require(fixture.settings.setDefaultDetectAds(since: AutoDownloadFixture.release(1), modelContext: context))
        await fixture.coordinator.runPass(modelContext: context)
        try #require(fixture.settings.detectAdsPendingPodcastID(forEpisodeID: fixture.id(1)) == fixture.feedURL)
        fixture.downloads.cancelDownload(episodeID: fixture.id(1), modelContext: context)
        try #require(fixture.downloads.startDownload(for: fixture.snapshot(1), modelContext: context))
        fixture.settings.load(modelContext: context)
        #expect(fixture.settings.detectAdsPendingPodcastIDsByEpisodeID.isEmpty)
    }

    @Test("Turning a show on downloads its newest release now and moves the watermark past it")
    func enableDownloadsNewestRelease() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }

        #expect(fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context))
        #expect(fixture.watermark == AutoDownloadFixture.release(2))
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])
        #expect(fixture.watermark == AutoDownloadFixture.release(3))
        #expect(fixture.settings.autoDownloadsNewEpisodes(forPodcastID: fixture.feedURL))
    }

    @Test("Every release sharing the newest timestamp downloads on enable")
    func enableDownloadsTiedNewestReleases() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3, 3])
        defer { fixture.tearDown() }

        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(2), fixture.id(3)])
    }

    @Test("Turning a show on skips a newest release that already has a download record")
    func enableSkipsExistingRecord() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        try await fixture.insertFailedRecord(index: 2)

        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs.isEmpty)
        #expect(fixture.downloads.record(for: fixture.id(2))?.state == .failed)
        #expect(fixture.watermark == AutoDownloadFixture.release(3))
        #expect(fixture.network.callCount == 0)
    }

    @Test("Enabling an uncached show skips its archive and caps the first batch of new releases")
    func enableWithNoEpisodes() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [])
        defer { fixture.tearDown() }

        try #require(fixture.coordinator.enableAutoDownload(
            forPodcastID: fixture.feedURL, detectingAds: true, modelContext: fixture.context
        ))
        await fixture.coordinator.runPass(modelContext: fixture.context)

        await fixture.refresh(releaseDays: [1, 2, 30])
        await fixture.coordinator.runPass(modelContext: fixture.context)
        #expect(fixture.watermark == AutoDownloadFixture.release(30))
        #expect(fixture.startedEpisodeIDs.isEmpty)
        #expect(fixture.settings.detectAdsPendingPodcastIDsByEpisodeID.isEmpty)
        #expect(fixture.network.callCount == 0)

        fixture.now = AutoDownloadFixture.release(34)
        await fixture.refresh(releaseDays: [1, 2, 30, 31, 32, 33, 34])
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(4), fixture.id(5), fixture.id(6)])
        #expect(fixture.watermark == AutoDownloadFixture.release(34))
    }

    @Test("A pass downloads only releases after the watermark, then moves it")
    func passDownloadsOnlyNewReleases() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        try await fixture.publish(releaseDays: [1, 2, 3, 4, 5])
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(2), fixture.id(3), fixture.id(4)])
        #expect(fixture.watermark == AutoDownloadFixture.release(5))
    }

    @Test("A pass starts at most the show's limit, and the skipped releases are never downloaded")
    func passIsCappedAtShowLimit() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1])
        defer { fixture.tearDown() }
        #expect(fixture.settings.setKeepLimitOverride(.two, forPodcastID: fixture.feedURL, modelContext: fixture.context))
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)
        #expect(fixture.startedEpisodeIDs == [fixture.id(0)])

        try await fixture.publish(releaseDays: [1, 2, 3, 4, 5])
        await fixture.coordinator.runPass(modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(0), fixture.id(3), fixture.id(4)])
        #expect(fixture.watermark == AutoDownloadFixture.release(5))
    }

    @Test("A full automatic queue defers a tied release together and resumes when there is room")
    func deferredReleaseResumes() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3, 4, 5, 6, 7, 8, 9])
        defer { fixture.tearDown() }
        let model = fixture.makeAppModel()
        let context = fixture.context
        try #require(model.setDefaultKeepLimit(.ten, modelContext: context))
        try #require(fixture.settings.setDefaultDetectAds(since: AutoDownloadFixture.base, modelContext: context))
        await model.runAutoDownloadPass(modelContext: context)
        try #require(fixture.startedEpisodeIDs.count == 9)

        try await fixture.publish(releaseDays: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 10])
        await model.runAutoDownloadPass(modelContext: context)
        #expect(fixture.watermark == AutoDownloadFixture.release(9))
        #expect(fixture.startedEpisodeIDs.count == 9)
        fixture.downloads.cancelDownload(episodeID: fixture.id(0), modelContext: context)

        #expect(await waitUntil { fixture.watermark == AutoDownloadFixture.release(10) })
        #expect(fixture.startedEpisodeIDs.count == 10)
        #expect(fixture.settings.detectAdsPendingPodcastID(forEpisodeID: fixture.id(9)) == fixture.feedURL)
        #expect(fixture.settings.detectAdsPendingPodcastID(forEpisodeID: fixture.id(10)) == fixture.feedURL)
    }

    @Test("Future-dated episodes are not released yet and never move the watermark")
    func futureDatedEpisodesWait() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 31])
        defer { fixture.tearDown() }

        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        #expect(fixture.watermark == AutoDownloadFixture.release(1))
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(1)])
        #expect(fixture.watermark == AutoDownloadFixture.release(2))

        fixture.now = AutoDownloadFixture.release(32)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(1), fixture.id(2)])
        #expect(fixture.watermark == AutoDownloadFixture.release(31))
    }

    @Test("Any existing download record keeps a new release from downloading automatically")
    func existingRecordBlocksCandidate() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        try await fixture.insertFailedRecord(index: 2)
        #expect(fixture.settings.setAutoDownloadsNewEpisodes(
            true,
            forPodcastID: fixture.feedURL,
            watermark: AutoDownloadFixture.release(1),
            modelContext: fixture.context
        ))

        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(1)])
        #expect(fixture.downloads.record(for: fixture.id(2))?.state == .failed)
        #expect(fixture.watermark == AutoDownloadFixture.release(3))
    }

    @Test(
        "Off Wi-Fi a pass keeps the watermark and the next Wi-Fi pass starts the same episodes",
        arguments: [
            NetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: false),
            NetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: true),
            NetworkPathSnapshot(isSatisfied: false, isExpensive: false, isConstrained: false),
        ]
    )
    func offWiFiPassDefers(path: NetworkPathSnapshot) async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        fixture.network.path = path

        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.network.callCount >= 1)
        #expect(fixture.startedEpisodeIDs.isEmpty)
        #expect(fixture.watermark == AutoDownloadFixture.release(2))

        fixture.network.path = AutoDownloadFixture.wiFi
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])
        #expect(fixture.watermark == AutoDownloadFixture.release(3))
    }

    @Test("With Wi-Fi Only off a pass never reads the network path")
    func wiFiOnlyOffIgnoresPath() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        fixture.network.path = NetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: true)
        #expect(fixture.settings.setAutoDownloadsRequireWiFi(false, modelContext: fixture.context))

        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])
        #expect(fixture.network.callCount == 0)
    }

    @Test("Passes with nothing new neither read the network nor start anything twice")
    func idlePassesAreIdempotent() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)
        let callsAfterFirstPass = fixture.network.callCount

        await fixture.coordinator.runPass(modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.network.callCount == callsAfterFirstPass)
        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])
        #expect(await waitUntil { fixture.downloader.requestCount == 1 })
    }

    @Test("A missing watermark heals at the newest release without downloading")
    func missingWatermarkHeals() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        #expect(fixture.settings.setAutoDownloadsNewEpisodes(true, forPodcastID: fixture.feedURL, modelContext: fixture.context))
        #expect(fixture.watermark == nil)

        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs.isEmpty)
        #expect(fixture.watermark == AutoDownloadFixture.release(3))
        #expect(fixture.network.callCount == 0)

        try await fixture.publish(releaseDays: [1, 2, 3, 4])
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(3)])
    }

    @Test("A deleted automatic download is not downloaded again")
    func deletedDownloadStaysDeleted() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)
        fixture.downloads.cancelDownload(episodeID: fixture.id(2), modelContext: fixture.context)
        #expect(fixture.downloads.record(for: fixture.id(2)) == nil)

        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.downloads.record(for: fixture.id(2)) == nil)
        #expect(fixture.startedEpisodeIDs.isEmpty)
    }

    @Test("A release downloaded by hand still moves the watermark, so deleting it later can't bring it back")
    func manualDownloadMovesWatermark() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1])
        defer { fixture.tearDown() }
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)
        try await fixture.publish(releaseDays: [1, 2])
        fixture.downloads.startDownload(for: try #require(fixture.episode(1)), modelContext: fixture.context)

        await fixture.coordinator.runPass(modelContext: fixture.context)
        #expect(fixture.watermark == AutoDownloadFixture.release(2))
        fixture.downloads.cancelDownload(episodeID: fixture.id(1), modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.downloads.record(for: fixture.id(1)) == nil)
    }

    @Test("Shows that are not subscribed are ignored")
    func unsubscribedShowsAreIgnored() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3], subscribes: false)
        defer { fixture.tearDown() }
        #expect(fixture.settings.setAutoDownloadsNewEpisodes(
            true,
            forPodcastID: fixture.feedURL,
            watermark: .distantPast,
            modelContext: fixture.context
        ))

        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.downloads.records.isEmpty)
        #expect(fixture.network.callCount == 0)
        #expect(fixture.watermark == .distantPast)
    }

    @Test("Requests during a pass coalesce into a single follow-up pass")
    func scheduledPassesCoalesce() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        // Off Wi-Fi the candidates stay, so every pass that runs reads the
        // path once; the count is the number of passes.
        fixture.network.path = NetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: false)
        fixture.network.isHeld = true
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        #expect(await waitUntil { fixture.network.callCount == 1 })

        for _ in 0..<3 {
            fixture.coordinator.schedulePass(modelContext: fixture.context)
        }
        fixture.network.isHeld = false
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.network.callCount == 2)
        #expect(fixture.startedEpisodeIDs.isEmpty)
    }

    @Test("Cancelling stops a pass at its network check with the watermark unchanged")
    func cancelStopsPassAtNetworkCheck() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        fixture.network.isHeld = true
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        #expect(await waitUntil { fixture.network.callCount == 1 })

        fixture.coordinator.cancelPendingWork()
        fixture.network.isHeld = false
        #expect(await waitUntil { fixture.network.returnCount == 1 })
        for _ in 0..<5 {
            await Task.yield()
        }

        #expect(fixture.startedEpisodeIDs.isEmpty)
        #expect(fixture.watermark == AutoDownloadFixture.release(2))

        await fixture.coordinator.runPass(modelContext: fixture.context)
        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])
    }

    @Test("A pass cancelled before it starts never downloads, even with Wi-Fi Only off")
    func passCancelledBeforeEntryDoesNothing() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        #expect(fixture.settings.setAutoDownloadsRequireWiFi(false, modelContext: fixture.context))

        // Synchronous with the enable: the scheduled task has not run yet.
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        fixture.coordinator.cancelPendingWork()
        for _ in 0..<20 {
            await Task.yield()
        }

        #expect(fixture.downloads.records.isEmpty)
        #expect(fixture.watermark == AutoDownloadFixture.release(2))
    }

    @Test("A cancelled pass never runs alongside the pass that replaces it")
    func cancelledPassNeverRunsBesideReplacement() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        fixture.network.path = NetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: false)
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        fixture.coordinator.cancelPendingWork()

        // Off Wi-Fi each pass that runs reads the path once and starts
        // nothing, so the count is the passes run. Requests made before the
        // replacement starts coalesce into it.
        fixture.coordinator.schedulePass(modelContext: fixture.context)
        fixture.coordinator.schedulePass(modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.network.callCount == 1)
        #expect(fixture.downloads.records.isEmpty)
    }

    @Test("When the last active scene leaves, a pass in flight stops and requests wait for activation")
    func backgroundSuspendsPasses() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        let scene = UUID()
        fixture.coordinator.setScene(scene, isActive: true)
        fixture.network.isHeld = true
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        #expect(await waitUntil { fixture.network.callCount == 1 })

        fixture.coordinator.setScene(scene, isActive: false)
        fixture.network.isHeld = false
        // A launch or refresh that decided earlier the scene was active.
        fixture.coordinator.schedulePass(modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)
        #expect(await waitUntil { fixture.network.returnCount == 1 })
        for _ in 0..<5 {
            await Task.yield()
        }

        #expect(fixture.network.callCount == 1)
        #expect(fixture.downloads.records.isEmpty)
        #expect(fixture.watermark == AutoDownloadFixture.release(2))

        fixture.coordinator.setScene(scene, isActive: true)
        #expect(fixture.downloads.records.isEmpty)
        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])
    }

    @Test("With two windows, one going inactive leaves passes running for the active one")
    func activeSceneKeepsGateOpen() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        let windowA = UUID()
        let windowB = UUID()
        fixture.coordinator.setScene(windowA, isActive: true)
        fixture.coordinator.setScene(windowB, isActive: true)

        fixture.coordinator.setScene(windowB, isActive: false)
        #expect(fixture.coordinator.isForeground)
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        await fixture.coordinator.runPass(modelContext: fixture.context)
        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])

        fixture.coordinator.removeScene(windowA)
        #expect(!fixture.coordinator.isForeground)
        fixture.coordinator.setScene(windowB, isActive: true)
        #expect(fixture.coordinator.isForeground)
    }

    @Test("Turning a show off through the app model removes its watermark")
    func appModelDisableClearsSettings() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let library = LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory())
        let appModel = OpenCastAppModel(
            library: library,
            currentNetworkPath: { AutoDownloadFixture.wiFi }
        )
        let feedURL = "https://example.com/app-model-auto.xml"

        let started = Date.now
        #expect(appModel.setAutoDownloadsNewEpisodes(true, forPodcastID: feedURL, modelContext: context))
        let watermark = try #require(appModel.downloadSettings.autoDownloadWatermark(forPodcastID: feedURL))
        #expect(watermark >= started)
        #expect(appModel.setAutoDownloadsNewEpisodes(false, forPodcastID: feedURL, modelContext: context))

        #expect(!appModel.downloadSettings.autoDownloadsNewEpisodes(forPodcastID: feedURL))
        #expect(appModel.downloadSettings.autoDownloadWatermark(forPodcastID: feedURL) == nil)
        appModel.setAutoDownloadsScene(UUID(), isActive: false)
    }

    @Test("Each download a pass starts for a show with Detect Ads in New Episodes leaves a marker")
    func passMarksDetectAdsDownloads() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)
        #expect(fixture.settings.setDetectsAdsInNewEpisodes(true, forPodcastID: fixture.feedURL, modelContext: fixture.context))

        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])
        #expect(fixture.settings.detectAdsPendingPodcastIDsByEpisodeID == [fixture.id(2): fixture.feedURL])

        try await fixture.publish(releaseDays: [1, 2, 3, 4, 5])
        await fixture.coordinator.runPass(modelContext: fixture.context)

        let expected = [fixture.id(2): fixture.feedURL, fixture.id(3): fixture.feedURL, fixture.id(4): fixture.feedURL]
        #expect(fixture.startedEpisodeIDs == [fixture.id(2), fixture.id(3), fixture.id(4)])
        #expect(fixture.settings.detectAdsPendingPodcastIDsByEpisodeID == expected)
        let reloaded = DownloadSettingsStore()
        reloaded.load(modelContext: fixture.context)
        #expect(reloaded.detectAdsPendingPodcastIDsByEpisodeID == expected)
    }

    @Test("A show without Detect Ads in New Episodes gets no marker for the downloads a pass starts")
    func passWithoutDetectAdsLeavesNoMarker() async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1, 2, 3])
        defer { fixture.tearDown() }
        fixture.coordinator.enableAutoDownload(forPodcastID: fixture.feedURL, modelContext: fixture.context)

        await fixture.coordinator.runPass(modelContext: fixture.context)

        #expect(fixture.startedEpisodeIDs == [fixture.id(2)])
        #expect(fixture.settings.detectAdsPendingPodcastIDsByEpisodeID.isEmpty)
        let reloaded = DownloadSettingsStore()
        reloaded.load(modelContext: fixture.context)
        #expect(reloaded.detectAdsPendingPodcastIDsByEpisodeID.isEmpty)
    }

    @Test("Detect Ads in New Episodes turns Download New Episodes on, and Download New Episodes off turns it off")
    func appModelDetectAdsFollowsDownloadNewEpisodes() async throws {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let appModel = OpenCastAppModel(
            library: LibraryStore(localCache: SQLiteLocalLibraryCacheStore.inMemory()),
            currentNetworkPath: { AutoDownloadFixture.wiFi }
        )
        defer { appModel.setAutoDownloadsScene(UUID(), isActive: false) }
        let feedURL = "https://example.com/app-model-detect-ads.xml"
        #expect(!appModel.downloadSettings.autoDownloadsNewEpisodes(forPodcastID: feedURL))

        let started = Date.now
        #expect(appModel.setDetectsAdsInNewEpisodes(true, forPodcastID: feedURL, modelContext: context))

        #expect(appModel.downloadSettings.detectsAdsInNewEpisodes(forPodcastID: feedURL))
        #expect(appModel.downloadSettings.autoDownloadsNewEpisodes(forPodcastID: feedURL))
        let watermark = try #require(appModel.downloadSettings.autoDownloadWatermark(forPodcastID: feedURL))
        #expect(watermark >= started)

        #expect(appModel.setAutoDownloadsNewEpisodes(false, forPodcastID: feedURL, modelContext: context))

        #expect(!appModel.downloadSettings.autoDownloadsNewEpisodes(forPodcastID: feedURL))
        #expect(!appModel.downloadSettings.detectsAdsInNewEpisodes(forPodcastID: feedURL))
        let reloaded = DownloadSettingsStore()
        reloaded.load(modelContext: context)
        #expect(reloaded.detectAdsOverride(forPodcastID: feedURL) == false)
        #expect(reloaded.autoDownloadOverride(forPodcastID: feedURL) == false)
    }

    @Test(
        "Clever Speed streams MP3s without adding a download on play or resume",
        arguments: [
            (true, "https://192.0.2.1/auto-0.mp3", 0.0, true, true, true),
            (false, "http://192.0.2.1/auto-0.MP3?source=test", 45.0, true, true, true),
            (true, "https://192.0.2.1/auto-0.mp3", 45.0, false, true, false),
            (true, "https://192.0.2.1/auto-0.m4a", 0.0, true, true, false),
            (true, "https://192.0.2.1/auto-0.mp3", 0.0, true, false, false),
        ]
    )
    func cleverSpeedStreamsWithoutDownloading(
        followed: Bool, audio: String, start: TimeInterval, allowsReader: Bool, enabled: Bool, usesReader: Bool
    ) async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1], subscribes: followed)
        defer { fixture.tearDown() }
        let model = fixture.makeAppModel()
        defer { model.playback.unload() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        if !allowsReader {
            defaults.set(false, forKey: OpenCastAppModel.progressiveMP3PreferenceKey)
        }
        model.progressiveMP3Defaults = defaults
        var episode = fixture.episodes[0]
        episode.audioURL = URL(string: audio)
        try #require(model.setPauseShorteningEnabled(enabled, modelContext: fixture.context))

        try model.playEpisode(EpisodeListItemSnapshot(episode: episode), at: start, modelContext: fixture.context)
        #expect((model.playback.progressiveDownload != nil) == usesReader)
        await settle()
        model.playback.pause()
        model.playback.play()
        await settle()

        #expect(fixture.downloader.requestCount == 0)
        #expect(fixture.downloads.records.isEmpty)
        #expect(fixture.settings.pauseShorteningDownloadMarks.isEmpty)
    }

    @Test("Restoring a show with its own Clever Speed keeps a timeline without saving a copy", arguments: [0.0, 600.0])
    func restoreCleverSpeedStream(savedDuration: TimeInterval) async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1])
        defer { fixture.tearDown() }
        try fixture.giveShowPauseShortening(true)
        try #require(fixture.library.updateProgress(
            episodeID: fixture.id(0), podcastID: fixture.feedURL, position: 120, duration: savedDuration, modelContext: fixture.context
        ))
        PlaybackRestorePreferenceStore().remember(fixture.id(0), sourcePlaylistID: nil, modelContext: fixture.context)

        let model = fixture.makeAppModel()
        defer { model.playback.unload() }
        #expect(model.playback.isPauseShorteningEnabled)
        let source = try #require(model.playback.progressiveDownload)
        #expect(source.sourceURL == fixture.episodes[0].audioURL)
        #expect(source.streamMetrics.requestCount == 0)
        #expect(model.playback.positionToSave > 0)
        #expect(model.playback.presentationDuration == 600)
        #expect(model.playback.duration == nil)
        model.playback.play()
        await settle()

        #expect(fixture.downloader.requestCount == 0)
        #expect(fixture.downloads.records.isEmpty)
        #expect(fixture.settings.pauseShorteningDownloadMarks.isEmpty)
    }

    @Test(
        "Clever Speed leaves a download the listener is running or has paused as it is",
        arguments: [EpisodeDownloadState.downloading, .paused]
    )
    func pauseShorteningLeavesExistingDownload(state: EpisodeDownloadState) async throws {
        let fixture = try await AutoDownloadFixture.make(releaseDays: [1])
        defer { fixture.tearDown() }
        let appModel = fixture.makeAppModel()
        defer { appModel.playback.unload() }
        #expect(fixture.downloads.startDownload(for: fixture.snapshot(0), modelContext: fixture.context))
        #expect(await waitUntil { fixture.downloader.requestCount == 1 })
        if state == .paused {
            fixture.downloads.pauseDownload(episodeID: fixture.id(0), modelContext: fixture.context)
        }
        #expect(await waitUntil { fixture.downloads.record(for: fixture.id(0))?.state == state })

        #expect(appModel.setPauseShorteningEnabled(true, modelContext: fixture.context))
        try appModel.playEpisode(fixture.snapshot(0), modelContext: fixture.context)
        await settle()

        #expect(fixture.downloads.record(for: fixture.id(0))?.state == state)
        #expect(fixture.downloader.requestCount == 1)
        #expect(fixture.settings.pauseShorteningDownloadMarks.isEmpty)
    }

    private func settle() async {
        for _ in 0..<200 {
            await Task.yield()
        }
    }
}

@MainActor
private final class AutoDownloadFixture {
    static let base = Date(timeIntervalSince1970: 1_780_000_000)
    nonisolated static let wiFi = NetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: false)
    nonisolated static let cellular = NetworkPathSnapshot(isSatisfied: true, isExpensive: true, isConstrained: false)
    nonisolated static let lowDataMode = NetworkPathSnapshot(isSatisfied: true, isExpensive: false, isConstrained: true)

    static func release(_ day: Int) -> Date {
        base.addingTimeInterval(Double(day) * 86_400)
    }

    let feedURL = "https://example.com/auto-download.xml"
    let context: ModelContext
    let cache: SQLiteLocalLibraryCacheStore
    let library: LibraryStore
    private let feedService = AutoDownloadFeedService()
    let downloader = RecordingHangingEpisodeAudioDownloader()
    let downloads: DownloadStore
    let settings = DownloadSettingsStore()
    let network = NetworkPathProbe()
    var now = AutoDownloadFixture.release(30)
    private(set) var episodes: [Episode] = []
    private(set) var coordinator: PodcastAutoDownloadCoordinator!

    private init(context: ModelContext, cache: SQLiteLocalLibraryCacheStore, fileStore: EpisodeDownloadFileStore) {
        self.context = context
        self.cache = cache
        library = LibraryStore(feedService: feedService, localCache: cache)
        downloads = DownloadStore(downloader: downloader, fileStore: fileStore)
    }

    static func make(releaseDays: [Int], subscribes: Bool = true) async throws -> AutoDownloadFixture {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "PodcastAutoDownloadCoordinatorTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = AutoDownloadFixture(
            context: ModelContext(container),
            cache: SQLiteLocalLibraryCacheStore.inMemory(),
            fileStore: EpisodeDownloadFileStore(baseDirectory: directory)
        )
        fixture.coordinator = PodcastAutoDownloadCoordinator(
            library: fixture.library,
            downloads: fixture.downloads,
            settings: fixture.settings,
            currentNetworkPath: { [network = fixture.network] in await network.current() },
            now: { [unowned fixture] in fixture.now }
        )
        if subscribes {
            fixture.context.insert(SubscriptionRecord(feedURL: fixture.feedURL, title: "Auto Show", subscribedAt: base))
            try fixture.context.save()
        }
        fixture.settings.load(modelContext: fixture.context)
        await fixture.downloads.load(modelContext: fixture.context)
        try await fixture.publish(releaseDays: releaseDays)
        return fixture
    }

    func publish(releaseDays: [Int]) async throws {
        try await cache.upsertCache(from: feed(releaseDays), refreshedAt: Self.base)
        await library.load(modelContext: context)
    }

    func refresh(releaseDays: [Int]) async {
        await feedService.publish(feed(releaseDays))
        await library.refresh(feedURL: feedURL, modelContext: context)
    }

    private func feed(_ releaseDays: [Int]) -> FeedSnapshot {
        let url = URL(string: feedURL)!
        let podcastID = URLCanonicalizer.podcastID(for: url)
        episodes = releaseDays.enumerated().map { index, day in
            // Never answers, so a stream of it stays requested instead of failing.
            let audioURL = URL(string: "https://192.0.2.1/auto-\(index).mp3")
            let publishedAt = Self.release(day)
            return Episode(
                id: EpisodeIdentity.makeID(
                    feedURL: url,
                    guid: "auto-\(index)",
                    audioURL: audioURL,
                    title: "Episode \(index)",
                    publishedAt: publishedAt
                ),
                podcastID: podcastID,
                podcastTitle: "Auto Show",
                title: "Episode \(index)",
                publishedAt: publishedAt,
                duration: 600,
                audioURL: audioURL,
                guid: "auto-\(index)"
            )
        }
        return FeedSnapshot(podcast: Podcast(id: podcastID, feedURL: url, title: "Auto Show"), episodes: episodes)
    }

    func id(_ index: Int) -> String {
        episodes[index].id.rawValue
    }

    func episode(_ index: Int) -> EpisodeListItemSnapshot? {
        library.episode(with: id(index))
    }

    func snapshot(_ index: Int) -> EpisodeListItemSnapshot {
        EpisodeListItemSnapshot(episode: episodes[index])
    }

    func giveShowPauseShortening(_ isOn: Bool) throws {
        let subscription = try #require(library.subscriptions.first)
        subscription.playbackRate = 1.5
        subscription.pauseShortening = isOn ? 2 : 1
        try context.save()
    }

    func makeAppModel() -> OpenCastAppModel {
        let appModel = OpenCastAppModel(
            library: library,
            downloads: downloads,
            downloadSettings: settings,
            currentNetworkPath: { [network] in await network.current() }
        )
        appModel.restorePlaybackSurfaceIfNeeded(modelContext: context)
        return appModel
    }

    var watermark: Date? {
        settings.autoDownloadWatermark(forPodcastID: feedURL)
    }

    var startedEpisodeIDs: Set<String> {
        Set(downloads.records.filter { $0.state == .downloading }.map(\.episodeID))
    }

    /// Only before any download starts: it reloads the download store, whose
    /// launch reconciliation would treat a live download as interrupted.
    func insertFailedRecord(index: Int) async throws {
        context.insert(
            EpisodeDownloadRecord(
                episodeID: id(index),
                podcastID: feedURL,
                sourceAudioURL: "https://cdn.example.com/auto-\(index).mp3",
                state: .failed,
                errorMessage: "The network connection was lost."
            )
        )
        try context.save()
        await downloads.load(modelContext: context)
    }

    func tearDown() {
        coordinator.cancelPendingWork()
        for record in downloads.records where record.state == .downloading {
            downloads.cancelDownload(episodeID: record.episodeID, modelContext: context)
        }
    }
}

private actor AutoDownloadFeedService: FeedService {
    private var snapshot: FeedSnapshot?

    func publish(_ snapshot: FeedSnapshot) {
        self.snapshot = snapshot
    }

    func fetchFeed(at url: URL) async throws -> FeedSnapshot {
        guard let snapshot, snapshot.podcast.feedURL == url else { throw CancellationError() }
        return snapshot
    }
}

@MainActor
private final class NetworkPathProbe {
    var path = AutoDownloadFixture.wiFi
    var isHeld = false
    private(set) var callCount = 0
    private(set) var returnCount = 0

    func current() async -> NetworkPathSnapshot {
        callCount += 1
        while isHeld {
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                // A cancelled pass can't sleep; yield instead of spinning.
                await Task.yield()
            }
        }
        returnCount += 1
        return path
    }
}
