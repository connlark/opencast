import Foundation
import OpenCastAnalysisProviders
import OpenCastCore
import OpenCastPlayback
import OpenCastTranscription
import SwiftData
import Testing
@testable import OpenCast

@MainActor
@Suite("Episode ad analysis zone mapper")
struct EpisodeAdAnalysisZoneMapperTests {
    @Test
    func sortsClampsDropsInvalidAndMergesKindAgnosticGaps() {
        let document = makeDocument(spans: [
            span(id: 4, kind: .insertedAd, start: 25.5, end: 45),
            span(id: 2, kind: .houseOrNetworkPromo, start: 5.8, end: 7),
            span(id: 5, kind: .hostReadAd, start: 12, end: 12),
            span(id: 1, kind: .hostReadAd, start: -5, end: 5),
            span(id: 6, kind: .insertedAd, start: .nan, end: 18),
            span(id: 3, kind: .hostReadAd, start: 20, end: 25)
        ])

        let zones = EpisodeAdAnalysisZoneMapper.zones(for: document, duration: 30)

        #expect(zones == [
            PlaybackSkipZone(id: 1, startTime: 0, endTime: 7),
            PlaybackSkipZone(id: 3, startTime: 20, endTime: 30)
        ])
    }

    @Test
    func gapsGreaterThanOneSecondRemainSeparate() {
        let document = makeDocument(spans: [
            span(id: 1, kind: .hostReadAd, start: 10, end: 12),
            span(id: 2, kind: .insertedAd, start: 13.2, end: 16)
        ])

        let zones = EpisodeAdAnalysisZoneMapper.zones(for: document, duration: 60)

        #expect(zones == [
            PlaybackSkipZone(id: 1, startTime: 10, endTime: 12),
            PlaybackSkipZone(id: 2, startTime: 13.2, endTime: 16)
        ])
    }

    @Test("A custom marker without an endpoint identity stays display-only after opt-in")
    func customAdRemainsDisplayOnly() throws {
        var document = makeDocument(spans: [
            span(id: 1, kind: .hostReadAd, start: 10, end: 20, confidence: 1)
        ])
        document.usesCustomEndpoint = true
        let saved = try JSONEncoder().encode(document)
        let loaded = try JSONDecoder().decode(EpisodeAdAnalysisDocument.self, from: saved)

        let tiers = EpisodeAdAnalysisZoneMapper.zoneTiers(for: loaded, duration: 60)
        #expect(tiers.autoSkip.isEmpty)
        #expect(tiers.displayOnly == [PlaybackSkipZone(id: 1, startTime: 10, endTime: 20)])
        #expect(EpisodeAdAnalysisZoneMapper.zoneTiers(for: loaded, duration: 60, customAutoSkipID: UUID()) == tiers)
    }

    @Test("Playback and episode detail follow the opt-in for the endpoint that detected the ads")
    func customAutoSkipFollowsEndpoint() async throws {
        let fixture = try await makeAppModelFixture()
        let playback = fixture.playback
        defer { playback.unload() }
        let appModel = fixture.appModel
        let keys = appModel.analysisKeys
        let endpoint = try CustomAnalysisEndpoint(
            baseURL: "https://example.com/v1", key: AnalysisRouteResolverTests.openAIKey, modelID: "vendor/model"
        )
        try keys.save(endpoint, syncs: false)
        var analysis = try seedCompletedAnalysis(
            transcript: makeTranscriptDocument(),
            spans: [
                span(id: 1, kind: .hostReadAd, start: 4, end: 9, confidence: 0.8),
                span(id: 2, kind: .insertedAd, start: 12, end: 18, confidence: 0.79)
            ],
            in: fixture
        ).analysis
        appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        analysis.model = "custom"
        analysis.usesCustomEndpoint = true
        analysis.customEndpointID = keys.customEndpointID
        try appModel.adAnalyses.importCompletedAnalysis(analysis, modelContext: fixture.context)
        try playback.load(makeEpisode(duration: 30, audioURL: fixture.audioURL))
        appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await appModel.waitForSkipZoneRefresh()
        let certain = PlaybackSkipZone(id: 1, startTime: 4, endTime: 9)
        let uncertain = PlaybackSkipZone(id: 2, startTime: 12, endTime: 18)
        #expect(playback.skipZones.isEmpty)
        #expect(appModel.displayOnlySkipZones == [certain, uncertain])

        let episode = analysedEpisodeSnapshot()
        try #require(await appModel.adFreePass.currentCompletedAnalysisVerdict(
            for: episode.episodeID,
            transcriptions: appModel.transcriptions,
            adAnalyses: appModel.adAnalyses
        ))
        #expect(appModel.currentAdFreePassPresentation == .completed(zoneCount: 2))
        let section = EpisodeAdAnalysisSectionModel()
        let initialKey = section.loadKey(appModel: appModel, episodeID: episode.episodeID)
        try keys.setCustomAutoSkip(true, for: endpoint)
        await appModel.waitForSkipZoneRefresh()
        #expect(playback.skipZones == [certain])
        #expect(appModel.displayOnlySkipZones == [uncertain])
        let enabledKey = section.loadKey(appModel: appModel, episodeID: episode.episodeID)
        #expect(enabledKey != initialKey)
        await section.load(appModel: appModel, episode: episode, key: enabledKey)
        #expect(section.zoneTiers(forKey: enabledKey, episodeID: episode.episodeID).autoSkip == [certain])

        try keys.setCustomAutoSkip(false, for: endpoint)
        #expect(playback.skipZones.isEmpty)
        await appModel.waitForSkipZoneRefresh()
        #expect(appModel.displayOnlySkipZones == [certain, uncertain])
        try keys.setCustomAutoSkip(true, for: endpoint)
        await appModel.waitForSkipZoneRefresh()
        try #require(playback.skipZones == [certain])
        let replacement = try CustomAnalysisEndpoint(
            baseURL: "https://example.com/v1", key: AnalysisRouteResolverTests.openAIKey, modelID: "vendor/other"
        )
        try keys.save(replacement, syncs: false)
        #expect(playback.skipZones.isEmpty)
        try keys.setCustomAutoSkip(true, for: replacement)
        await appModel.waitForSkipZoneRefresh()
        #expect(playback.skipZones.isEmpty)
        #expect(appModel.displayOnlySkipZones == [certain, uncertain])
    }

    @Test
    func confidenceFloorSplitsTiersExactlyAtPointEight() {
        let document = makeDocument(spans: [
            span(id: 1, kind: .hostReadAd, start: 10, end: 20, confidence: 0.80),
            span(id: 2, kind: .insertedAd, start: 30, end: 40, confidence: 0.79),
            span(id: 3, kind: .hostReadAd, start: 50, end: 60, confidence: 1.0),
            span(id: 4, kind: .insertedAd, start: 70, end: 80, confidence: 0.0)
        ])

        let tiers = EpisodeAdAnalysisZoneMapper.zoneTiers(for: document, duration: 100)

        #expect(tiers.autoSkip == [
            PlaybackSkipZone(id: 1, startTime: 10, endTime: 20),
            PlaybackSkipZone(id: 3, startTime: 50, endTime: 60)
        ])
        #expect(tiers.displayOnly == [
            PlaybackSkipZone(id: 2, startTime: 30, endTime: 40),
            PlaybackSkipZone(id: 4, startTime: 70, endTime: 80)
        ])
    }

    @Test func overlappingConfidenceTiersRetainOnlyUncertainTailsInEitherOrder() {
        let high = [span(id: 1, kind: .hostReadAd, start: 10, end: 20), span(id: 2, kind: .hostReadAd, start: 30, end: 40)]
        let low = [span(id: 3, kind: .hostReadAd, start: 10, end: 20, confidence: 0.5),
                   span(id: 4, kind: .hostReadAd, start: 12, end: 18, confidence: 0.5),
                   span(id: 5, kind: .hostReadAd, start: 5, end: 45, confidence: 0.5)]
        for spans in [high + low, Array(low.reversed()) + Array(high.reversed())] {
            let document = makeDocument(spans: spans)
            let tiers = EpisodeAdAnalysisZoneMapper.zoneTiers(for: document, duration: 100)
            #expect(tiers.autoSkip == [.init(id: 1, startTime: 10, endTime: 20), .init(id: 2, startTime: 30, endTime: 40)])
            #expect(tiers.displayOnly.map(\.startTime) == [5, 20, 40])
            #expect(tiers.displayOnly.map(\.endTime) == [10, 30, 45])
        }
    }

    @Test
    func tiersMergeInternallyButDisplayOnlyNeverExtendsAutoSkip() {
        let document = makeDocument(spans: [
            span(id: 1, kind: .hostReadAd, start: 10, end: 20, confidence: 0.9),
            span(id: 2, kind: .insertedAd, start: 20.5, end: 30, confidence: 0.5),
            span(id: 3, kind: .insertedAd, start: 30.5, end: 40, confidence: 0.6),
            span(id: 4, kind: .hostReadAd, start: 40.5, end: 50, confidence: 0.95)
        ])

        let tiers = EpisodeAdAnalysisZoneMapper.zoneTiers(for: document, duration: 100)

        #expect(tiers.autoSkip == [
            PlaybackSkipZone(id: 1, startTime: 10, endTime: 20),
            PlaybackSkipZone(id: 4, startTime: 40.5, endTime: 50)
        ])
        #expect(tiers.displayOnly == [
            PlaybackSkipZone(id: 2, startTime: 20.5, endTime: 40)
        ])
    }

    @Test
    func missingDurationKeepsFiniteTimelineBounds() {
        let document = makeDocument(spans: [
            span(id: 1, kind: .hostReadAd, start: 30, end: 75)
        ])

        let zones = EpisodeAdAnalysisZoneMapper.zones(for: document, duration: nil)

        #expect(zones == [
            PlaybackSkipZone(id: 1, startTime: 30, endTime: 75)
        ])
    }

    @Test
    func appModelPushesFreshZonesAndClearsStaleOrDeletedAnalysis() async throws {
        let fixture = try await makeAppModelFixture()
        let context = fixture.context
        let transcriptFileStore = fixture.transcriptFileStore
        let adAnalysisFileStore = fixture.adAnalysisFileStore
        let playback = fixture.playback
        let appModel = fixture.appModel
        let transcript = makeTranscriptDocument()
        let seeded = try seedCompletedAnalysis(
            transcript: transcript,
            spans: [
                span(id: 1, kind: .hostReadAd, start: 4, end: 9),
                span(id: 2, kind: .insertedAd, start: 12, end: 18, confidence: 0.5)
            ],
            in: fixture
        )
        let analysis = seeded.analysis
        let analysisRelativePath = seeded.analysisRelativePath
        let transcriptRelativePath = seeded.transcriptRelativePath

        appModel.loadLocalTranscriptionState(modelContext: context)
        try playback.load(makeEpisode(duration: 30, audioURL: fixture.audioURL), startPosition: 0)
        appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await appModel.waitForSkipZoneRefresh()
        #expect(playback.skipZones == [
            PlaybackSkipZone(id: 1, startTime: 4, endTime: 9)
        ])
        #expect(appModel.displayOnlySkipZones == [
            PlaybackSkipZone(id: 2, startTime: 12, endTime: 18)
        ])

        let staleTranscript = makeTranscriptDocument(updatedAt: transcript.updatedAt.addingTimeInterval(5))
        try transcriptFileStore.write(staleTranscript, relativePath: transcriptRelativePath)
        appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await appModel.waitForSkipZoneRefresh()
        #expect(playback.skipZones == [])
        #expect(appModel.displayOnlySkipZones == [])

        try transcriptFileStore.write(transcript, relativePath: transcriptRelativePath)
        appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await appModel.waitForSkipZoneRefresh()
        #expect(playback.skipZones == [
            PlaybackSkipZone(id: 1, startTime: 4, endTime: 9)
        ])

        // An ads_only document is outdated even with current transcript inputs.
        var outdatedPolicyAnalysis = analysis
        outdatedPolicyAnalysis.policy = "ads_only"
        try adAnalysisFileStore.write(outdatedPolicyAnalysis, relativePath: analysisRelativePath)
        appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await appModel.waitForSkipZoneRefresh()
        #expect(playback.skipZones == [])
        #expect(appModel.displayOnlySkipZones == [])

        try adAnalysisFileStore.write(analysis, relativePath: analysisRelativePath)
        appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await appModel.waitForSkipZoneRefresh()
        #expect(playback.skipZones == [
            PlaybackSkipZone(id: 1, startTime: 4, endTime: 9)
        ])

        appModel.deleteEpisodeAdAnalysis(episodeID: transcript.episodeID, modelContext: context)
        await appModel.waitForSkipZoneRefresh()
        #expect(playback.skipZones == [])
        #expect(appModel.displayOnlySkipZones == [])
    }

    @Test
    func staleZoneResultForSwitchedAwayEpisodeDoesNotInstall() async throws {
        let fixture = try await makeAppModelFixture()
        let transcript = makeTranscriptDocument()
        try seedCompletedAnalysis(
            transcript: transcript,
            spans: [span(id: 1, kind: .hostReadAd, start: 4, end: 9)],
            in: fixture
        )

        fixture.appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        await fixture.appModel.waitForSkipZoneRefresh()
        try fixture.playback.load(makeEpisode(duration: 30, audioURL: fixture.audioURL), startPosition: 0)
        fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()

        try fixture.playback.load(makeOtherEpisode(duration: 45), startPosition: 0)
        await fixture.appModel.waitForSkipZoneRefresh()
        #expect(fixture.playback.skipZones == [])
        #expect(fixture.appModel.displayOnlySkipZones == [])
    }

    @Test
    func synchronousOutroCompletionPreservesAdvancedEpisodeZones() async throws {
        let fixture = try await makeAppModelFixture()
        let transcript = makeTranscriptDocument(audioDuration: 60)
        try seedCompletedAnalysis(
            transcript: transcript,
            spans: [
                span(id: 1, kind: .hostReadAd, start: 40, end: 55),
                span(id: 2, kind: .insertedAd, start: 10, end: 20, confidence: 0.5)
            ],
            in: fixture
        )
        fixture.appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        await fixture.appModel.waitForSkipZoneRefresh()

        var didCompleteFirstEpisode = false
        fixture.playback.setEpisodeFinishedHandler { _, _ in
            didCompleteFirstEpisode = true
            try? fixture.playback.load(makeOtherEpisode(duration: 45))
            fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        }
        try fixture.playback.load(
            makeEpisode(duration: 60, audioURL: fixture.audioURL),
            startPosition: 45,
            boundaries: PlaybackEpisodeBoundaries(skipOutroSeconds: 10)
        )

        fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await fixture.appModel.waitForSkipZoneRefresh()

        #expect(didCompleteFirstEpisode)
        #expect(fixture.playback.currentEpisode?.id.rawValue == "other-episode")
        #expect(fixture.playback.skipZones == [])
        #expect(fixture.appModel.displayOnlySkipZones == [])
    }

    @Test("Analysis completion while backgrounded switches a stream before enabling skips")
    func backgroundAnalysisUsesMatchingDownload() async throws {
        let fixture = try await makeAppModelFixture()
        defer { fixture.playback.unload() }
        fixture.appModel.isSceneActive = false
        let stream = makeEpisode(duration: 30, audioURL: URL(string: "https://example.com/episode.mp3")!)
        try fixture.playback.load(stream)
        try seedCompletedAnalysis(
            transcript: makeTranscriptDocument(),
            spans: [span(id: 1, kind: .hostReadAd, start: 4, end: 9)],
            in: fixture
        )
        fixture.appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await fixture.appModel.waitForSkipZoneRefresh()

        #expect(fixture.playback.currentItemSourceIdentity?.assetURL == fixture.audioURL)
        #expect(fixture.playback.skipZones == [PlaybackSkipZone(id: 1, startTime: 4, endTime: 9)])
    }

    @Test("A stream switched to a matching download installs the zones once a pass makes the download trusted by adopting its hash")
    func streamSwitchedToDownloadTrustedByAdoptionInstallsZones() async throws {
        let fixture = try await makeAppModelFixture(downloadSHA256: "")
        defer { fixture.playback.unload() }
        try fixture.playback.load(makeEpisode(duration: 30, audioURL: URL(string: "https://example.com/episode.mp3")!))
        try seedCompletedAnalysis(
            transcript: makeTranscriptDocument(),
            spans: [span(id: 1, kind: .hostReadAd, start: 4, end: 9)],
            in: fixture
        )
        fixture.appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await fixture.appModel.waitForSkipZoneRefresh()

        // The file plays, but an unhashed download cannot vouch for the bytes.
        #expect(fixture.playback.currentItemSourceIdentity?.assetURL == fixture.audioURL)
        #expect(fixture.playback.skipZones.isEmpty)

        let downloads = fixture.appModel.downloads
        let download = try #require(downloads.record(for: "episode"))
        let measuredFile = try #require(downloads.completedFileStamp(of: download))
        let adopted = try downloads.adoptSourceHash(
            "source",
            byteCount: 123,
            measuredFile: measuredFile,
            for: "episode",
            modelContext: fixture.context
        )
        #expect(adopted)
        await fixture.appModel.waitForSkipZoneRefresh()

        #expect(fixture.playback.currentItemSourceIdentity?.assetURL == fixture.audioURL)
        #expect(fixture.playback.skipZones == [PlaybackSkipZone(id: 1, startTime: 4, endTime: 9)])
    }

    @Test("A different downloaded assembly cannot use an old analysis")
    func mismatchedDownloadDisablesSkipZones() async throws {
        let fixture = try await makeAppModelFixture()
        defer { fixture.playback.unload() }
        try seedCompletedAnalysis(
            transcript: makeTranscriptDocument(),
            spans: [span(id: 1, kind: .hostReadAd, start: 4, end: 9)],
            in: fixture
        )
        fixture.appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        try fixture.playback.load(makeEpisode(duration: 30, audioURL: fixture.audioURL))
        fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await fixture.appModel.waitForSkipZoneRefresh()
        #expect(fixture.playback.skipZones.count == 1)

        let download = try #require(fixture.appModel.downloads.record(for: "episode"))
        download.sourceFileSHA256 = "different-assembly"
        fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        #expect(fixture.playback.skipZones.isEmpty)
        await fixture.appModel.waitForSkipZoneRefresh()
        #expect(fixture.playback.skipZones.isEmpty)
        #expect(fixture.appModel.displayOnlySkipZones.isEmpty)
    }

    @Test("A stream without the analyzed download never receives skip zones")
    func streamWithoutDownloadDisablesSkipZones() async throws {
        let fixture = try await makeAppModelFixture()
        defer { fixture.playback.unload() }
        try seedCompletedAnalysis(
            transcript: makeTranscriptDocument(),
            spans: [span(id: 1, kind: .hostReadAd, start: 4, end: 9)],
            in: fixture
        )
        fixture.appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        let download = try #require(fixture.appModel.downloads.record(for: "episode"))
        fixture.appModel.downloads.deleteDownload(download, modelContext: fixture.context)
        try fixture.playback.load(makeEpisode(duration: 30, audioURL: URL(string: "https://example.com/episode.mp3")!))
        fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await fixture.appModel.waitForSkipZoneRefresh()

        #expect(fixture.playback.currentItemSourceIdentity?.kind == .networkStream)
        #expect(fixture.playback.skipZones.isEmpty)
    }

    @Test("A same-episode source change during document loading invalidates skip installation")
    func sourceChangeDuringZoneLoadDisablesSkipZones() async throws {
        let fixture = try await makeAppModelFixture()
        defer { fixture.playback.unload() }
        try seedCompletedAnalysis(
            transcript: makeTranscriptDocument(),
            spans: [span(id: 1, kind: .hostReadAd, start: 4, end: 9)],
            in: fixture
        )
        fixture.appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        try fixture.playback.load(makeEpisode(duration: 30, audioURL: fixture.audioURL))
        fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        try fixture.playback.load(makeEpisode(duration: 30, audioURL: URL(string: "https://example.com/episode.mp3")!))
        await fixture.appModel.waitForSkipZoneRefresh()

        #expect(fixture.playback.currentItemSourceIdentity?.kind == .networkStream)
        #expect(fixture.playback.skipZones.isEmpty)
    }

    @Test("RSS duration cannot truncate analyzed zones or rewind a matching local resume")
    func shorterRSSDurationDoesNotTruncateAnalyzedAudio() async throws {
        let fixture = try await makeAppModelFixture()
        defer { fixture.playback.unload() }
        try seedCompletedAnalysis(
            transcript: makeTranscriptDocument(),
            spans: [span(id: 1, kind: .hostReadAd, start: 26, end: 29)],
            in: fixture
        )
        fixture.appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        let snapshot = EpisodeListItemSnapshot.fixture(
            episodeID: "episode", podcastID: "podcast", title: "Episode",
            duration: 15, audioURL: "https://example.com/episode.mp3", guid: nil
        )
        let download = try #require(fixture.appModel.downloads.record(for: "episode"))
        let resolved = try fixture.appModel.resolvedPlaybackEpisode(
            for: snapshot, source: .downloaded(download), modelContext: fixture.context
        )
        #expect(resolved.duration == 30)
        try fixture.playback.load(resolved, startPosition: 24)
        #expect(fixture.playback.position == 24)
        fixture.appModel.refreshPlaybackSkipZonesForCurrentEpisode()
        await fixture.appModel.waitForSkipZoneRefresh()
        #expect(fixture.playback.skipZones == [PlaybackSkipZone(id: 1, startTime: 26, endTime: 29)])
    }

    @Test(
        "A current analysis offers Detect Ads Again in the menus and the Sound Lab, and a tap follows the stored mode, once its download's file is gone or drifted",
        arguments: [DownloadFileDefect.missing, .drifted]
    )
    func defectiveDownloadDetachesEveryAction(defect: DownloadFileDefect) async throws {
        let fixture = try await makeAppModelFixture()
        defer { fixture.playback.unload() }
        try seedCompletedAnalysis(
            transcript: makeTranscriptDocument(),
            spans: [span(id: 1, kind: .hostReadAd, start: 4, end: 9)],
            in: fixture
        )
        let appModel = fixture.appModel
        appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        #expect(appModel.adDetectionSettings.setMode(.cloud, modelContext: fixture.context))
        let episode = analysedEpisodeSnapshot()
        #expect(await appModel.adFreePass.currentCompletedAnalysisVerdict(
            for: episode.episodeID,
            transcriptions: appModel.transcriptions,
            adAnalyses: appModel.adAnalyses
        ))

        #expect(appModel.detectAdsMenuState(for: episode) == .detected)
        #expect(soundLabPresentation(for: episode, appModel: appModel) == .completed(zoneCount: 0))
        #expect(appModel.detectAdsTapDecision(for: episode) == .runOnDevice)

        try defect.apply(to: fixture.audioURL)

        // The record still reads completed; only the trusted form sees it.
        #expect(appModel.downloads.record(for: episode.episodeID)?.state == .completed)
        #expect(appModel.isAdAnalysisAttachedByRecord(for: episode.episodeID))
        #expect(appModel.detectAdsMenuState(for: episode) == .detectAgain)
        #expect(soundLabPresentation(for: episode, appModel: appModel) == .detached)
        #expect(appModel.detectAdsTapDecision(for: episode) == .runCloud)
    }

    @Test("The page reads its analysis detached once the download is deleted: the deletion re-keys the load and the rail stays")
    func sectionModelReadsDeletedDownloadAsDetached() async throws {
        let fixture = try await makeAppModelFixture()
        defer { fixture.playback.unload() }
        try seedCompletedAnalysis(
            transcript: makeTranscriptDocument(),
            spans: [span(id: 1, kind: .hostReadAd, start: 4, end: 9)],
            in: fixture
        )
        let appModel = fixture.appModel
        appModel.loadLocalTranscriptionState(modelContext: fixture.context)
        let episode = analysedEpisodeSnapshot()
        let section = EpisodeAdAnalysisSectionModel()

        let attachedKey = section.loadKey(appModel: appModel, episodeID: episode.episodeID)
        await section.load(appModel: appModel, episode: episode, key: attachedKey)
        #expect(section.hasCurrentAnalysis(forKey: attachedKey, episodeID: episode.episodeID))
        #expect(section.isAnalysisAttached(forKey: attachedKey, episodeID: episode.episodeID))

        let download = try #require(appModel.downloads.record(for: episode.episodeID))
        appModel.downloads.deleteDownload(download, modelContext: fixture.context)
        let detachedKey = section.loadKey(appModel: appModel, episodeID: episode.episodeID)
        #expect(detachedKey != attachedKey)
        await section.load(appModel: appModel, episode: episode, key: detachedKey)

        #expect(section.hasCurrentAnalysis(forKey: detachedKey, episodeID: episode.episodeID))
        #expect(!section.isAnalysisAttached(forKey: detachedKey, episodeID: episode.episodeID))
        #expect(section.zoneTiers(forKey: detachedKey, episodeID: episode.episodeID).autoSkip == [
            PlaybackSkipZone(id: 1, startTime: 4, endTime: 9)
        ])
    }

    private func analysedEpisodeSnapshot() -> EpisodeListItemSnapshot {
        .fixture(
            episodeID: "episode", podcastID: "podcast", title: "Episode",
            duration: 30, audioURL: "https://example.com/episode.mp3", guid: nil
        )
    }

    private func soundLabPresentation(
        for episode: EpisodeListItemSnapshot,
        appModel: OpenCastAppModel
    ) -> EpisodeAdFreePassPresentation {
        appModel.adFreePass.presentation(
            for: episode,
            downloads: appModel.downloads,
            transcriptionModels: appModel.transcriptionModels,
            appleSpeechAssets: appModel.appleSpeechAssets,
            transcriptions: appModel.transcriptions,
            adAnalyses: appModel.adAnalyses,
            currentZoneCount: 0,
            podcastLanguageCode: nil
        )
    }

    private struct AppModelFixture {
        let context: ModelContext
        let transcriptFileStore: EpisodeTranscriptFileStore
        let adAnalysisFileStore: EpisodeAdAnalysisFileStore
        let playback: AVFoundationPlaybackController
        let appModel: OpenCastAppModel
        let audioURL: URL
    }

    /// `downloadSHA256` empty leaves the completed download unhashed, as a
    /// pause or a launch finalize completes one.
    private func makeAppModelFixture(downloadSHA256: String = "source") async throws -> AppModelFixture {
        let container = try OpenCastModelContainerFactory.make(inMemory: true)
        let context = ModelContext(container)
        let temporaryDirectory = try makeTemporaryDirectory()
        let transcriptFileStore = EpisodeTranscriptFileStore(baseDirectory: temporaryDirectory)
        let adAnalysisFileStore = EpisodeAdAnalysisFileStore(baseDirectory: temporaryDirectory)
        let downloadFileStore = EpisodeDownloadFileStore(baseDirectory: temporaryDirectory.appending(path: "audio"))
        let downloads = DownloadStore(fileStore: downloadFileStore)
        let relativePath = downloadFileStore.relativePath(
            episodeID: "episode", sourceAudioURL: URL(string: "https://example.com/episode.mp3")!
        )
        try downloadFileStore.prepareDownloadsDirectory()
        let audioURL = downloadFileStore.fileURL(relativePath: relativePath)
        try Data(repeating: 0, count: 123).write(to: audioURL)
        let download = EpisodeDownloadRecord(
            episodeID: "episode", podcastID: "podcast", sourceAudioURL: "https://example.com/episode.mp3",
            localRelativePath: relativePath, state: .completed, bytesReceived: 123
        )
        download.sourceFileSHA256 = downloadSHA256
        context.insert(download)
        try context.save()
        await downloads.load(modelContext: context)
        let transcriptions = EpisodeTranscriptionStore(fileStore: transcriptFileStore)
        let adAnalyses = EpisodeAdAnalysisStore(
            client: UnusedEpisodeAdAnalysisClient(),
            fileStore: adAnalysisFileStore
        )
        let playback = AVFoundationPlaybackController()
        let appModel = OpenCastAppModel(
            downloads: downloads,
            transcriptions: transcriptions,
            adAnalyses: adAnalyses,
            analysisKeys: AnalysisProviderKeyStore(storage: InMemoryAnalysisProviderKeyStorage()),
            analysisRuns: AnalysisRunRecordStore(directory: temporaryDirectory.appending(path: "runs")),
            playback: playback,
            allowsAutomaticFeedRefresh: false
        )
        return AppModelFixture(
            context: context,
            transcriptFileStore: transcriptFileStore,
            adAnalysisFileStore: adAnalysisFileStore,
            playback: playback,
            appModel: appModel,
            audioURL: audioURL
        )
    }

    @discardableResult
    private func seedCompletedAnalysis(
        transcript: EpisodeTranscriptDocument,
        spans: [EpisodeAdAnalysisSpan],
        in fixture: AppModelFixture
    ) throws -> (
        analysis: EpisodeAdAnalysisDocument,
        analysisRelativePath: String,
        transcriptRelativePath: String
    ) {
        let transcriptRelativePath = fixture.transcriptFileStore.relativePath(
            episodeID: transcript.episodeID,
            fingerprint: "transcript"
        )
        try fixture.transcriptFileStore.write(transcript, relativePath: transcriptRelativePath)
        fixture.context.insert(EpisodeTranscriptRecord(
            episodeID: transcript.episodeID,
            podcastID: transcript.podcastID,
            sourceAudioURL: transcript.sourceAudioURL,
            sourceFileByteCount: transcript.sourceFileByteCount,
            sourceFileSHA256: transcript.sourceFileSHA256,
            modelIdentifier: transcript.modelIdentifier,
            modelVersion: transcript.modelVersion,
            modelTreeSHA256: transcript.modelTreeSHA256,
            languageCode: transcript.languageCode,
            state: .completed,
            audioDuration: transcript.audioDuration,
            completedDuration: transcript.audioDuration,
            checkpointCount: 0,
            transcriptRelativePath: transcriptRelativePath,
            createdAt: transcript.createdAt,
            updatedAt: transcript.updatedAt
        ))

        let fingerprint = fixture.adAnalysisFileStore.transcriptFingerprint(for: transcript)
        let analysis = makeDocument(
            transcript: transcript,
            fingerprint: fingerprint,
            spans: spans
        )
        let analysisRelativePath = fixture.adAnalysisFileStore.relativePath(
            episodeID: transcript.episodeID,
            transcriptFingerprint: fingerprint
        )
        try fixture.adAnalysisFileStore.write(analysis, relativePath: analysisRelativePath)
        fixture.context.insert(EpisodeAdAnalysisRecord(
            episodeID: transcript.episodeID,
            podcastID: transcript.podcastID,
            transcriptFingerprint: fingerprint,
            transcriptUpdatedAt: transcript.updatedAt,
            transcriptSegmentCount: transcript.segments.count,
            transcriptState: .completed,
            state: .completed,
            analysisRelativePath: analysisRelativePath,
            model: analysis.model,
            policy: analysis.policy,
            spanCount: analysis.spans.count,
            warningCount: 0,
            createdAt: analysis.createdAt,
            updatedAt: analysis.updatedAt
        ))
        try fixture.context.save()
        return (analysis, analysisRelativePath, transcriptRelativePath)
    }

    private func makeDocument(spans: [EpisodeAdAnalysisSpan]) -> EpisodeAdAnalysisDocument {
        EpisodeAdAnalysisDocument(
            schemaVersion: EpisodeAdAnalysisContract.schemaVersion,
            episodeID: "episode",
            podcastID: "podcast",
            requestID: "request",
            transcriptFingerprint: "fingerprint",
            transcriptUpdatedAt: Date(timeIntervalSince1970: 1_780_000_000),
            transcriptSegmentCount: 1,
            model: "gemini-test",
            policy: EpisodeAdAnalysisContract.expectedPolicy,
            spans: spans,
            warnings: [],
            usage: nil,
            createdAt: Date(timeIntervalSince1970: 1_780_000_001),
            updatedAt: Date(timeIntervalSince1970: 1_780_000_002)
        )
    }

    private func makeDocument(
        transcript: EpisodeTranscriptDocument,
        fingerprint: String,
        spans: [EpisodeAdAnalysisSpan]
    ) -> EpisodeAdAnalysisDocument {
        EpisodeAdAnalysisDocument(
            schemaVersion: EpisodeAdAnalysisContract.schemaVersion,
            episodeID: transcript.episodeID,
            podcastID: transcript.podcastID,
            requestID: "request",
            transcriptFingerprint: fingerprint,
            transcriptUpdatedAt: transcript.updatedAt,
            transcriptSegmentCount: transcript.segments.count,
            model: "gemini-test",
            policy: EpisodeAdAnalysisContract.expectedPolicy,
            spans: spans,
            warnings: [],
            usage: nil,
            createdAt: Date(timeIntervalSince1970: 1_780_000_001),
            updatedAt: Date(timeIntervalSince1970: 1_780_000_002)
        )
    }

    private func makeTranscriptDocument(
        audioDuration: TimeInterval = 30,
        updatedAt: Date = Date(timeIntervalSince1970: 1_780_000_000)
    ) -> EpisodeTranscriptDocument {
        let segments = [
            OpenCastTranscriptSegment(
                id: 0,
                start: 0,
                end: 4,
                text: "Welcome back.",
                avgLogProbability: -0.1,
                noSpeechProbability: 0.01
            ),
            OpenCastTranscriptSegment(
                id: 1,
                start: 4,
                end: 9,
                text: "This episode is brought to you by Example.",
                avgLogProbability: -0.1,
                noSpeechProbability: 0.01
            )
        ]

        return EpisodeTranscriptDocument(
            schemaVersion: 1,
            episodeID: "episode",
            podcastID: "podcast",
            sourceAudioURL: "https://example.com/episode.mp3",
            sourceFileByteCount: 123,
            sourceFileSHA256: "source",
            modelIdentifier: "model",
            modelVersion: "v1",
            modelTreeSHA256: "tree",
            languageCode: "en",
            audioDuration: audioDuration,
            checkpoints: [],
            segments: segments,
            text: segments.map(\.text).joined(separator: " "),
            timings: EpisodeTranscriptTimings(),
            createdAt: updatedAt.addingTimeInterval(-10),
            updatedAt: updatedAt
        )
    }

    private func makeEpisode(duration: TimeInterval, audioURL: URL) -> Episode {
        Episode(
            id: EpisodeID(rawValue: "episode"),
            podcastID: PodcastID(rawValue: "podcast"),
            podcastTitle: "Podcast",
            title: "Episode",
            duration: duration,
            audioURL: audioURL
        )
    }

    private func makeOtherEpisode(duration: TimeInterval) -> Episode {
        Episode(
            id: EpisodeID(rawValue: "other-episode"),
            podcastID: PodcastID(rawValue: "podcast"),
            podcastTitle: "Podcast",
            title: "Other Episode",
            duration: duration,
            audioURL: URL(filePath: "/tmp/opencast-zone-mapper-test-other.m4a")
        )
    }

    private func span(
        id: Int,
        kind: EpisodeAdAnalysisSpanKind,
        start: TimeInterval,
        end: TimeInterval,
        confidence: Double = 0.9
    ) -> EpisodeAdAnalysisSpan {
        EpisodeAdAnalysisSpan(
            id: id,
            kind: kind,
            label: "Span \(id)",
            startSegmentID: id,
            endSegmentID: id,
            startTime: start,
            endTime: end,
            confidence: confidence,
            evidenceQuote: "example"
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "OpenCastZoneMapperTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private struct UnusedEpisodeAdAnalysisClient: EpisodeAdAnalysisClient {
    func pollJob(id: String) async throws -> EpisodeAdAnalysisJobPollOutcome {
        throw EpisodeAdAnalysisError.clientDisabled
    }
}
