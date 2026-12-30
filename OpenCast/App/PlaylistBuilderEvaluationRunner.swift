#if DEBUG
import CryptoKit
import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import OpenCastCore
import OSLog
import SQLite3
import SwiftData
import UIKit

/// Each case runs on stores built for it, in memory with CloudKit off, in an app whose own stores are
/// in memory too. The report holds closed values and counts: titles and request text stay in those
/// stores and never reach the log.
enum PlaylistBuilderEvaluationRunner {
    nonisolated static let requestArgument = "--opencast-run-playlist-builder-evaluation"
    nonisolated static let requestEnvironmentKey = "OPENCAST_RUN_PLAYLIST_BUILDER_EVALUATION"
    static let transportArgument = "--opencast-playlist-builder-evaluation-transport"
    static let transportEnvironmentKey = "OPENCAST_PLAYLIST_BUILDER_EVALUATION_TRANSPORT"
    nonisolated static let keyEnvironmentKey = "OPENCAST_PLAYLIST_BUILDER_EVALUATION_KEY"
    static let identifyArgument = "--opencast-playlist-builder-evaluation-identify"
    static let nonceArgument = "--opencast-playlist-builder-evaluation-nonce"
    static let reservationArgument = "--opencast-playlist-builder-evaluation-reservation"
    /// Moves with the case file's format and the report's shape; the host checks it before it hands
    /// over a key.
    static let protocolVersion = 2

    static let inputDirectory = URL.documentsDirectory
        .appending(path: "PlaylistBuilderEvaluationInputs", directoryHint: .isDirectory)
    static let outputDirectory = URL.documentsDirectory
        .appending(path: "PlaylistBuilderEvaluation", directoryHint: .isDirectory)
    static var reportURL: URL {
        outputDirectory.appending(path: "report.json")
    }

    private static var feedsDirectory: URL {
        inputDirectory.appending(path: "feeds", directoryHint: .isDirectory)
    }

    private static let logger = Logger(subsystem: "com.connor.opencast", category: "PlaylistBuilderEvaluation")
    private static let isolatedStore = "in_memory_cloudkit_off"
    private static var hasStarted = false
    private static var lastSummary: PlaylistBuilderRunSummary?

    nonisolated static var isRequested: Bool {
        let processInfo = ProcessInfo.processInfo
        return processInfo.arguments.contains(requestArgument)
            || processInfo.environment[requestEnvironmentKey] == "1"
    }

    static func runIfRequested() async {
        guard isRequested, !hasStarted else {
            return
        }
        hasStarted = true
        await run()
    }

    private static func run() async {
        // A long run must not lock the screen: a suspended app makes every turn in flight time out.
        let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
        }
        let arguments = ProcessInfo.processInfo.arguments
        var report = Report(
            protocol: protocolVersion,
            bundleVersion: AnalysisPolicySnapshot.baked.bundle.bundleVersion,
            deviceModel: UIDevice.current.model,
            systemVersion: UIDevice.current.systemVersion,
            startedAt: .now
        )
        if let nonce = BenchmarkHarnessSupport.argumentValue(from: arguments, flag: identifyArgument) {
            report.nonce = nonce
            identify(&report)
            return
        }
        report.nonce = BenchmarkHarnessSupport.argumentValue(from: arguments, flag: nonceArgument)
        report.reservation = BenchmarkHarnessSupport.argumentValue(from: arguments, flag: reservationArgument)
        do {
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            guard report.nonce != nil, let reservation = report.reservation else {
                throw InputError.noLaunchIdentity
            }
            let file = try PlaylistBuilderEvaluationCaseFile.read(Data(contentsOf: inputDirectory.appending(path: "cases.json")))
            report.attempt = file.attempt
            save(report)
            try requireIsolatedApp()
            report.appStore = isolatedStore
            let attempt = try file.bound(reservation: reservation)
            let launch = try Launch.resolve(provider: attempt.provider)
            if launch.transport == .scripted {
                // Loads the app's own download store, as a Siri playback request would, so every scripted
                // launch exercises the sweep that its throwaway folder keeps off the listener's downloads.
                await OpenCastAppRuntime.shared.appModel.downloads.load(modelContext: OpenCastAppRuntime.shared.modelContainer.mainContext)
                // Asks for the catalog as an entity query does, and records that the request was refused.
                report.systemRequestRefused = await systemRequestIsRefused()
            }
            report.transport = launch.transport.rawValue
            report.provider = attempt.provider.rawValue
            save(report)
            logger.log(
                "evaluation started case=\(attempt.evaluationCase.id, privacy: .public) transport=\(launch.transport.rawValue, privacy: .public) provider=\(attempt.provider.rawValue, privacy: .public) app_store=\(isolatedStore, privacy: .public)"
            )
            let caseReport = await run(attempt, referenceDate: file.referenceDate, launch: launch) { partial in
                report.cases = [partial]
                save(report)
            }
            report.cases = [caseReport]
            logger.log(
                "case \(caseReport.id, privacy: .public) store=\(caseReport.store ?? "none", privacy: .public) endings=\(caseReport.requests.map(\.ending).joined(separator: ","), privacy: .public) dispatches=\(caseReport.dispatches.count, privacy: .public) failed=\(caseReport.error != nil, privacy: .public)"
            )
            // Only a case that ended with every dispatch answered is final; anything else leaves the
            // reservation for the host to hold.
            report.status = Task.isCancelled || caseReport.dispatchesInFlight > 0 ? "interrupted" : "completed"
        } catch is CancellationError {
            report.status = "interrupted"
            report.error = "Cancelled before the case finished."
        } catch {
            report.status = "failed"
            report.error = describe(error)
            logger.error("evaluation setup failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        report.finishedAt = .now
        save(report)
        logger.log("evaluation finished status=\(report.status, privacy: .public)")
    }

    /// Answers the host's check of the installed runner, with no key and no inputs read. It also
    /// clears any staged inputs, since a device's host cannot remove files from the container.
    private static func identify(_ report: inout Report) {
        do {
            try? FileManager.default.removeItem(at: inputDirectory)
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            try requireIsolatedApp()
            report.appStore = isolatedStore
            report.status = "identified"
        } catch {
            report.status = "failed"
            report.error = describe(error)
        }
        report.finishedAt = .now
        save(report)
    }

    private static func systemRequestIsRefused() async -> Bool {
        do {
            _ = try await OpenCastIntentAccess.catalog()
            return false
        } catch OpenCastSystemActionError.libraryUnavailable {
            return true
        } catch {
            return false
        }
    }

    /// Fixture data must never reach a store on disk or a CloudKit container, the app's own included.
    private static func requireIsolatedApp() throws {
        let runtime = OpenCastAppRuntime.shared
        guard runtime.launchConfiguration.usesInMemoryStore,
              runtime.modelContainer.configurations.allSatisfy({ $0.isStoredInMemoryOnly && $0.cloudKitContainerIdentifier == nil })
        else {
            throw InputError.appStoreNotIsolated
        }
    }

    private static func run(
        _ attempt: PlaylistBuilderEvaluationCaseFile.Bound,
        referenceDate: String?,
        launch: Launch,
        checkpoint: (CaseReport) -> Void
    ) async -> CaseReport {
        let evaluationCase = attempt.evaluationCase
        var report = CaseReport(id: evaluationCase.id, library: evaluationCase.libraryFile, scored: evaluationCase.scored ?? true)
        lastSummary = nil
        var sent: PlaylistBuilderEvaluationProviderClient?
        do {
            let file = try await LibraryFile.load(inputDirectory.appending(path: evaluationCase.libraryFile))
            let now = try referenceNow(evaluationCase.referenceDate ?? referenceDate ?? file.referenceDate)
            let script = try launch.transport == .scripted ? Script(evaluationCase, provider: attempt.provider) : nil
            let base: any AnalysisHTTPClient = if let script {
                AnalysisUITestConversationClient(script.responses)
            } else {
                URLSessionAnalysisHTTPClient()
            }
            let client = PlaylistBuilderEvaluationProviderClient(
                base,
                provider: attempt.provider,
                model: attempt.model,
                inputBudgetTokens: attempt.inputBudgetTokens,
                outputCap: attempt.maxOutputTokens,
                marker: evaluationCase.marker
            )
            sent = client
            let seedStart = ContinuousClock.now
            let stores = try await Stores(file, now: now, launch: launch, client: client)
            report.store = isolatedStore
            report.seed = stores.seed
            report.seed?.milliseconds = milliseconds(from: seedStart)
            checkpoint(report)
            guard !report.scored || stores.seed.join.isOneToOne else {
                throw InputError.fixtureJoinIncomplete
            }

            let snapshotStart = ContinuousClock.now
            let snapshot = PlaylistBuilderLibrarySnapshot.capture(library: stores.library, playlists: stores.playlists)
            report.snapshotMilliseconds = milliseconds(from: snapshotStart)
            let adapter = PlaylistBuilderAppLibrary(snapshot: snapshot, cache: stores.library.localCache) { _, _ in
                PlaylistBuilderRulePreview(episodes: [], total: 0)
            }

            let session = PlaylistBuilderSession(stores.dependencies)
            defer {
                session.close()
            }
            session.prepare(modelContext: stores.context)
            report.provider = session.provider?.rawValue
            report.model = session.modelID
            guard session.provider == attempt.provider, session.modelID == attempt.model else {
                throw InputError.sessionNotTheAttempts
            }
            guard stores.dependencies.policy.playlistBuilder()?.policy.limits.maxOutputTokens == attempt.maxOutputTokens else {
                throw InputError.outputCapNotTheAttempts
            }
            var timings: [Int: StepTiming] = [:]
            for text in evaluationCase.requests {
                let request = await send(
                    text,
                    to: session,
                    context: stores.context,
                    client: client,
                    labels: script?.labels,
                    timings: &timings
                )
                report.requests.append(request)
                report.fill(session: session, timings: timings, adapter: adapter, refs: stores.refs, marker: evaluationCase.marker, tally: client.tally)
                report.summary = lastSummary
                checkpoint(report)
                guard request.continues, !Task.isCancelled else {
                    break
                }
            }
        } catch {
            report.error = describe(error)
        }
        if let sent {
            report.record(sent.tally, marker: evaluationCase.marker)
        }
        report.summary = lastSummary
        return report
    }

    private static func send(
        _ text: String,
        to session: PlaylistBuilderSession,
        context: ModelContext,
        client: PlaylistBuilderEvaluationProviderClient,
        labels: [String]?,
        timings: inout [Int: StepTiming]
    ) async -> RequestReport {
        let first = client.tally.dispatches.count
        let request = session.requests.count
        let started = ContinuousClock.now
        session.send(text, modelContext: context)
        // Changes within one main-actor turn arrive together, so a step can be first seen finished.
        for await (isIdle, steps) in Observations({ (session.activity == .idle, session.steps.map { ($0.id, $0.state == .running) }) }) {
            let now = milliseconds(from: started)
            for (id, isRunning) in steps {
                if timings[id] == nil {
                    timings[id] = StepTiming(request: request, startMilliseconds: now)
                }
                if !isRunning, timings[id]?.finishMilliseconds == nil {
                    timings[id]?.finishMilliseconds = now
                }
            }
            if isIdle {
                break
            }
        }
        let elapsed = milliseconds(from: started)
        let exchanges = client.tally.dispatches.enumerated().dropFirst(first).map { index, dispatch in
            ExchangeReport(
                dispatch,
                served: labels.map { index < $0.count ? $0[index] : "out_of_script" },
                since: started
            )
        }
        let ending = endingName(session.ending)
        let requestID = session.requests.count - 1
        return RequestReport(
            ending: ending.name,
            detail: ending.detail,
            continues: ending.continues && session.endOfConversation == nil,
            canContinue: session.canContinue,
            elapsedMilliseconds: elapsed,
            draftsStanding: session.drafts.count,
            madeDraft: session.requests.last?.madeDraft ?? false,
            madeDraftHandles: session.drafts.filter { $0.requestID == requestID }.map(\.id),
            inputTokens: lastSummary?.inputTokens,
            outputTokens: lastSummary?.outputTokens,
            exchanges: exchanges
        )
    }

    private static func endingName(_ ending: PlaylistBuilderSession.Ending?) -> (name: String, detail: String?, continues: Bool) {
        switch ending {
        case .proposed?: ("proposed", nil, true)
        case .noProposal?: ("no_proposal", nil, true)
        case .limitReached(let limit)?: ("limit_reached", limit.rawValue, true)
        case .stopped?: ("stopped", nil, false)
        case .failed(let failure)?: ("failed", failure.rawValue, false)
        case .keyRequired(let reason)?: ("key_required", reason.rawValue, false)
        case .freeTierKey?: ("free_tier_key", nil, false)
        case .keyCheckInconclusive?: ("key_check_inconclusive", nil, false)
        case .consentRequired?: ("consent_required", nil, false)
        case .providerChanged?: ("provider_changed", nil, false)
        case .unavailable?: ("unavailable", nil, false)
        case nil: ("none", nil, false)
        }
    }

    private static func failureName(_ failure: AnalysisHTTPFailure) -> String {
        switch failure {
        case .timeout: "timeout"
        case .network: "network"
        case .localNetworkDenied: "local_network_denied"
        case .oversizedBody: "oversized_body"
        }
    }

    private static func referenceNow(_ day: String) throws -> Date {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard parts.count == 3,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
        else {
            throw InputError.unreadableReferenceDate(day)
        }
        return date
    }

    private static func milliseconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant = ContinuousClock.now
    ) -> Double {
        start.duration(to: end) / .milliseconds(1)
    }

    private static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: type(of: error))
    }

    private static func save(_ report: Report) {
        do {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: reportURL, options: .atomic)
        } catch {
            logger.error("report write failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private nonisolated enum InputError: LocalizedError {
        case unknownTransport(String)
        case missingKey
        case noLaunchIdentity
        case appStoreNotIsolated
        case unreadableLibrary(String)
        case notALibrary(String)
        case missingFeed(String)
        case unreadableReferenceDate(String)
        case unknownScript
        case scriptDoesNotFit
        case storeNotIsolated
        case libraryNotLoaded
        case fixtureJoinIncomplete
        case sessionNotTheAttempts
        case outputCapNotTheAttempts

        var errorDescription: String? {
            switch self {
            case .unknownTransport(let name): "The transport \(name) is neither live nor scripted."
            case .missingKey: "A live run needs its key in \(PlaylistBuilderEvaluationRunner.keyEnvironmentKey)."
            case .noLaunchIdentity: "The launch names no nonce or no reservation, so nothing was read."
            case .appStoreNotIsolated: "The app was not launched with its stores in memory, so nothing was imported."
            case .unreadableLibrary(let file): "The library \(file) cannot be opened or read."
            case .notALibrary(let file): "The library \(file) is not in the \(LibraryFile.format) format."
            case .missingFeed(let show): "No feed file is staged for \(show)."
            case .unreadableReferenceDate(let day): "The reference date \(day) is not YYYY-MM-DD."
            case .unknownScript: "A scripted case names no script this runner has, or leaves out what it needs."
            case .scriptDoesNotFit: "The script's request count is not the case's."
            case .storeNotIsolated: "The store is not in memory with CloudKit off, so nothing was seeded."
            case .libraryNotLoaded: "The imported library did not load."
            case .fixtureJoinIncomplete: "A fixture key is matched by no app episode or by more than one, so nothing was sent."
            case .sessionNotTheAttempts: "The session's provider or model is not the attempt's, so nothing was sent."
            case .outputCapNotTheAttempts: "The policy's output cap a send is not the attempt's, so nothing was sent."
            }
        }
    }

    // MARK: - Launch

    private enum Transport: String {
        case live
        case scripted
    }

    private struct Launch {
        var transport: Transport
        var provider: AnalysisProvider
        var keys: InMemoryAnalysisProviderKeyStorage

        static func resolve(provider: AnalysisProvider) throws -> Launch {
            let processInfo = ProcessInfo.processInfo
            let environment = processInfo.environment
            let transportName = BenchmarkHarnessSupport.argumentValue(from: processInfo.arguments, flag: transportArgument)
                ?? environment[transportEnvironmentKey]
                ?? Transport.live.rawValue
            guard let transport = Transport(rawValue: transportName) else {
                throw InputError.unknownTransport(transportName)
            }
            let key: AnalysisProviderKey
            switch transport {
            case .scripted:
                key = AnalysisUITestFixtures.key(for: provider)
            case .live:
                guard let read = environment[keyEnvironmentKey].flatMap(AnalysisProviderKey.init) else {
                    throw InputError.missingKey
                }
                key = read
            }
            return Launch(
                transport: transport,
                provider: provider,
                keys: InMemoryAnalysisProviderKeyStorage(seeded: [provider: (key, syncs: false)])
            )
        }
    }

    // MARK: - Inputs

    /// The fixture kit's library file, read whole and closed again.
    private nonisolated struct LibraryFile: Sendable {
        nonisolated struct Show: Sendable {
            var row: Int
            var evalKey: String
            var feedAddress: String
            var feedURL: URL
            var podcastID: PodcastID
        }

        nonisolated struct Episode: Sendable {
            var row: Int
            var evalKey: String
            var state: PlaylistBuilderListeningState
        }

        nonisolated struct Playlist: Sendable {
            var name: String
            var isSmart: Bool
            var rule: String?
            var episodeRows: [Int]
        }

        nonisolated enum Value {
            case integer(Int)
            case text(String)
            case null

            var integer: Int? {
                if case .integer(let value) = self { value } else { nil }
            }

            var text: String? {
                if case .text(let value) = self { value } else { nil }
            }
        }

        static let format = "playlist-builder-library/1"

        var name: String
        var referenceDate: String
        /// The file that replaces one show's feed, named for that show's Apple id.
        var mutation: String?
        var shows: [Show]
        var episodes: [Episode]
        var playlists: [Playlist]

        @concurrent
        static func load(_ url: URL) async throws -> LibraryFile {
            let name = url.lastPathComponent
            var handle: OpaquePointer?
            guard sqlite3_open_v2(url.path(percentEncoded: false), &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                  let database = handle
            else {
                sqlite3_close(handle)
                throw InputError.unreadableLibrary(name)
            }
            defer {
                sqlite3_close(database)
            }

            var meta: [String: String] = [:]
            for row in try rows(database, "SELECT key, value FROM meta", file: name) {
                if let key = row[0].text, let value = row[1].text {
                    meta[key] = value
                }
            }
            guard meta["format"] == format, let referenceDate = meta["reference_date"] else {
                throw InputError.notALibrary(name)
            }

            var shows: [Show] = []
            for row in try rows(database, "SELECT id, eval_key, feed_url FROM shows ORDER BY id", file: name) {
                guard let id = row[0].integer, let evalKey = row[1].text,
                      let address = row[2].text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let feedURL = URL(string: address)
                else {
                    throw InputError.notALibrary(name)
                }
                shows.append(Show(
                    row: id,
                    evalKey: evalKey,
                    feedAddress: address,
                    feedURL: feedURL,
                    podcastID: URLCanonicalizer.podcastID(for: feedURL)
                ))
            }

            var episodes: [Episode] = []
            for row in try rows(database, "SELECT id, eval_key, state FROM episodes ORDER BY id", file: name) {
                guard let id = row[0].integer, let evalKey = row[1].text else {
                    throw InputError.notALibrary(name)
                }
                episodes.append(Episode(
                    row: id,
                    evalKey: evalKey,
                    state: row[2].text.flatMap(PlaylistBuilderListeningState.init(rawValue:)) ?? .unplayed
                ))
            }

            var items: [Int: [Int]] = [:]
            for row in try rows(database, "SELECT playlist_id, episode_id FROM playlist_items ORDER BY playlist_id, position", file: name) {
                if let playlist = row[0].integer, let episode = row[1].integer {
                    items[playlist, default: []].append(episode)
                }
            }
            var playlists: [Playlist] = []
            for row in try rows(database, "SELECT id, name, kind, rule FROM playlists ORDER BY id", file: name) {
                guard let id = row[0].integer else {
                    continue
                }
                playlists.append(Playlist(name: row[1].text ?? "", isSmart: row[2].text == "smart", rule: row[3].text, episodeRows: items[id] ?? []))
            }
            return LibraryFile(
                name: name,
                referenceDate: referenceDate,
                mutation: meta["mutation"].flatMap { $0.isEmpty ? nil : $0 },
                shows: shows,
                episodes: episodes,
                playlists: playlists
            )
        }

        /// Each show's own feed address, to the staged copy of its feed.
        func feedFiles(in folder: URL) throws -> [URL: URL] {
            var files: [URL: URL] = [:]
            for show in shows {
                guard show.evalKey.hasPrefix("apple:") else {
                    throw InputError.notALibrary(name)
                }
                let appleID = show.evalKey.dropFirst("apple:".count)
                let fileName = mutation.flatMap { mutated in mutated.prefix(while: \.isNumber) == appleID ? mutated : nil } ?? "\(appleID).xml"
                let file = folder.appending(path: fileName)
                guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
                    throw InputError.missingFeed(show.evalKey)
                }
                files[show.feedURL] = file
            }
            return files
        }

        private static func rows(_ database: OpaquePointer, _ sql: String, file: String) throws -> [[Value]] {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else {
                throw InputError.unreadableLibrary(file)
            }
            defer {
                sqlite3_finalize(statement)
            }
            var rows: [[Value]] = []
            while true {
                let step = sqlite3_step(statement)
                guard step == SQLITE_ROW else {
                    guard step == SQLITE_DONE else {
                        throw InputError.unreadableLibrary(file)
                    }
                    return rows
                }
                rows.append((0..<sqlite3_column_count(statement)).map { column in
                    switch sqlite3_column_type(statement, column) {
                    case SQLITE_INTEGER: .integer(Int(sqlite3_column_int64(statement, column)))
                    case SQLITE_TEXT: .text(String(cString: sqlite3_column_text(statement, column)))
                    default: .null
                    }
                })
            }
        }
    }

    // MARK: - Stores

    private struct FixtureRef: Encodable {
        var row: Int
        var evalKey: String
    }

    /// Shows by podcast id; episodes by the pair, because the app can repeat an episode id across shows.
    private struct FixtureRefs {
        var shows: [String: FixtureRef] = [:]
        var episodes: [PlaylistBuilderEpisodeRef: FixtureRef] = [:]
    }

    private struct Stores {
        let container: ModelContainer
        let library: LibraryStore
        let playlists: PlaylistStore
        let dependencies: PlaylistBuilderSessionDependencies
        let refs: FixtureRefs
        let seed: SeedReport

        var context: ModelContext {
            container.mainContext
        }

        init(_ file: LibraryFile, now: Date, launch: Launch, client: PlaylistBuilderEvaluationProviderClient) async throws {
            let container = try OpenCastModelContainerFactory.make(inMemory: true)
            guard container.configurations.allSatisfy({ $0.isStoredInMemoryOnly && $0.cloudKitContainerIdentifier == nil }) else {
                throw InputError.storeNotIsolated
            }
            let context = container.mainContext
            let cache = SQLiteLocalLibraryCacheStore.inMemory()
            let feeds = try PlaylistBuilderEvaluationFeedClient(files: file.feedFiles(in: PlaylistBuilderEvaluationRunner.feedsDirectory))
            let library = LibraryStore(feedService: DefaultFeedService(httpClient: feeds), localCache: cache, now: { now })

            let importStart = ContinuousClock.now
            for show in file.shows {
                try await library.subscribe(to: show.feedAddress, modelContext: context, reloadAfter: false)
            }
            let importMilliseconds = PlaylistBuilderEvaluationRunner.milliseconds(from: importStart)

            var refs = FixtureRefs()
            for show in file.shows {
                refs.shows[show.podcastID.rawValue] = FixtureRef(row: show.row, evalKey: show.evalKey)
            }
            let join = try await Self.join(file, cache: cache)
            refs.episodes = join.refs
            var progressRows = 0
            for (episode, state) in join.seeded {
                if let progress = Self.progress(of: episode, state: state, now: now) {
                    context.insert(progress)
                    progressRows += 1
                }
            }
            try library.saveSyncedStore(context)
            // Ready before the library loads, so its own preparation finds nothing to rebuild.
            let indexStart = ContinuousClock.now
            try await cache.prepareEpisodeSearchIndex()
            let indexMilliseconds = PlaylistBuilderEvaluationRunner.milliseconds(from: indexStart)

            guard await library.load(modelContext: context) else {
                throw InputError.libraryNotLoaded
            }
            let playlists = PlaylistStore(saveSyncedStore: { try library.saveSyncedStore($0) }, now: { now })
            playlists.load(modelContext: context)
            let seededPlaylists = Self.seedPlaylists(file.playlists, into: playlists, library: library, refs: refs, context: context)

            let policy = AnalysisPolicySnapshotStore.fixed(.baked)
            let keys = AnalysisProviderKeyStore(storage: launch.keys)
            await keys.refreshPresences()
            let selection = AnalysisProviderSelectionStore()
            let runs = AnalysisRunRecordStore(
                directory: FileManager.default.temporaryDirectory
                    .appending(path: "PlaylistBuilderEvaluationRuns-\(UUID().uuidString)", directoryHint: .isDirectory)
            )
            let trialDefaults = UserDefaults(suiteName: "opencast.evaluation.trial-status.\(UUID().uuidString)") ?? .standard
            let routes = AnalysisRouteResolver(
                keys: keys,
                policy: policy,
                storedChoice: { selection.storedChoice(for: $0) },
                trialStatus: AnalysisTrialStatusCache(defaults: trialDefaults) { nil },
                trial: AnalysisTrialConnection(isFixture: true),
                trialReachability: AnalysisTrialReachability { false },
                runs: runs
            )
            let consent = PlaylistBuilderConsentStore()
            consent.grant(launch.provider, modelContext: context)

            self.container = container
            self.library = library
            self.playlists = playlists
            self.refs = refs
            seed = SeedReport(
                shows: file.shows.count,
                fixtureEpisodes: file.episodes.count,
                feedRequestsRefused: feeds.refusedRequests,
                importMilliseconds: importMilliseconds,
                join: join.report,
                loadedEpisodes: library.episodes.count,
                progressRows: progressRows,
                playlists: seededPlaylists,
                playlistsSkipped: file.playlists.count - seededPlaylists,
                indexMilliseconds: indexMilliseconds
            )
            dependencies = PlaylistBuilderSessionDependencies(
                isEnabled: true,
                library: library,
                playlists: playlists,
                policy: policy,
                keys: keys,
                selection: selection,
                routes: routes,
                // The fixture's tier answer returns before any transport is built, so no probe leaves;
                // every conversation request goes through this attempt's client.
                transports: AnalysisTransportFactory(
                    policy: policy,
                    runs: runs,
                    keys: launch.keys,
                    fixture: AnalysisUITestTransportMode(answer: .fixture, holds: false, tierAnswer: .notFreeTier, conversationClient: client),
                    client: client
                ),
                usage: AnalysisUsageStore(),
                consent: consent,
                downloadRecords: { [] },
                writeSummary: { PlaylistBuilderEvaluationRunner.lastSummary = $0 },
                now: { now }
            )
        }

        /// Only a fixture key matched by exactly one app episode carries the fixture's listening state.
        private static func join(
            _ file: LibraryFile,
            cache: any LocalLibraryCacheStore
        ) async throws -> (report: JoinReport, refs: [PlaylistBuilderEpisodeRef: FixtureRef], seeded: [(EpisodeListItemSnapshot, PlaylistBuilderListeningState)]) {
            let fixtureByKey = Dictionary(file.episodes.map { ($0.evalKey, $0) }) { first, _ in first }
            var matches: [String: [EpisodeListItemSnapshot]] = [:]
            var appEpisodes = 0
            var withoutKey = 0
            for show in file.shows {
                for episode in try await cache.cachedEpisodes(forPodcastID: show.podcastID.rawValue) {
                    appEpisodes += 1
                    guard let key = fixtureKey(of: episode, show: show.evalKey), fixtureByKey[key] != nil else {
                        withoutKey += 1
                        continue
                    }
                    matches[key, default: []].append(episode)
                }
            }
            var refs: [PlaylistBuilderEpisodeRef: FixtureRef] = [:]
            var seeded: [(EpisodeListItemSnapshot, PlaylistBuilderListeningState)] = []
            for (key, episodes) in matches {
                guard let fixture = fixtureByKey[key] else {
                    continue
                }
                for episode in episodes {
                    refs[PlaylistBuilderEpisodeRef(podcastID: episode.podcastID, episodeID: episode.episodeID)] = FixtureRef(row: fixture.row, evalKey: key)
                }
                if episodes.count == 1, let episode = episodes.first {
                    seeded.append((episode, fixture.state))
                }
            }
            let report = JoinReport(
                fixtureKeysMatchedOnce: matches.values.count(where: { $0.count == 1 }),
                fixtureKeysUnmatched: fixtureByKey.count - matches.count,
                fixtureKeysMatchedMoreThanOnce: matches.values.count(where: { $0.count > 1 }),
                appEpisodes: appEpisodes,
                appEpisodesWithoutFixtureKey: withoutKey
            )
            return (report, refs, seeded)
        }

        /// The fixture kit's key: the show's, then 16 hex of the sha256 of the GUID, else of the
        /// enclosure address.
        private static func fixtureKey(of episode: EpisodeListItemSnapshot, show: String) -> String? {
            let guid = episode.guid?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let source = guid.flatMap({ $0.isEmpty ? nil : $0 }) ?? episode.audioURL else {
                return nil
            }
            let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
            return "\(show)/\(digest.prefix(16))"
        }

        private static func progress(
            of episode: EpisodeListItemSnapshot,
            state: PlaylistBuilderListeningState,
            now: Date
        ) -> EpisodeProgressRecord? {
            switch state {
            case .unplayed:
                nil
            case .inProgress:
                EpisodeProgressRecord(
                    episodeID: episode.episodeID,
                    podcastID: episode.podcastID,
                    position: episode.duration.map { max($0 / 3, 1) } ?? 60,
                    duration: episode.duration,
                    updatedAt: now
                )
            case .played:
                EpisodeProgressRecord(
                    episodeID: episode.episodeID,
                    podcastID: episode.podcastID,
                    duration: episode.duration,
                    isPlayed: true,
                    updatedAt: now
                )
            }
        }

        /// Returns how many were created. A smart rule goes through the builder's own mapping, so one
        /// with a clause the app has no preset for is left out, as a proposal would be.
        private static func seedPlaylists(
            _ seeds: [LibraryFile.Playlist],
            into playlists: PlaylistStore,
            library: LibraryStore,
            refs: FixtureRefs,
            context: ModelContext
        ) -> Int {
            let snapshotsByRow = Dictionary(
                library.episodes.compactMap { snapshot in
                    refs.episodes[PlaylistBuilderEpisodeRef(podcastID: snapshot.podcastID, episodeID: snapshot.episodeID)].map { ($0.row, snapshot) }
                }
            ) { first, _ in first }
            let podcastIDsByEvalKey = Dictionary(refs.shows.map { ($0.value.evalKey, $0.key) }) { first, _ in first }
            let followed = Set(refs.shows.keys)
            var created = 0
            for seed in seeds {
                if seed.isSmart {
                    guard let rule = smartRule(seed.rule, podcastIDs: podcastIDsByEvalKey).flatMap({ PlaylistRule($0, followed: followed) }),
                          playlists.create(name: seed.name, kind: .smart, rule: rule, modelContext: context) != nil
                    else {
                        continue
                    }
                } else {
                    guard let playlist = playlists.create(name: seed.name, kind: .manual, modelContext: context) else {
                        continue
                    }
                    let episodes = seed.episodeRows.compactMap { snapshotsByRow[$0] }
                    if !episodes.isEmpty {
                        playlists.add(episodes, to: playlist.playlistID, modelContext: context)
                    }
                }
                created += 1
            }
            return created
        }

        private static func smartRule(_ json: String?, podcastIDs: [String: String]) -> PlaylistBuilderSmartRule<PlaylistBuilderShowRef>? {
            guard let json, let rule = try? JSONParser.parse(json),
                  let sort = rule["sort"]?.stringValue.flatMap(PlaylistBuilderSort.init(rawValue:))
            else {
                return nil
            }
            func shows(_ name: String) -> [PlaylistBuilderShowRef]? {
                rule[name]?.arrayValue.map { keys in
                    keys.compactMap { $0.stringValue.flatMap { podcastIDs[$0] }.map(PlaylistBuilderShowRef.init(podcastID:)) }
                }
            }
            func integer(_ name: String) -> Int? {
                if case .number(.unsigned(let value))? = rule[name] { Int(exactly: value) } else { nil }
            }
            return PlaylistBuilderSmartRule(
                shows: shows("shows"),
                priorityShows: shows("priority_shows") ?? [],
                state: rule["state"]?.stringValue.flatMap(PlaylistBuilderListeningState.init(rawValue:)),
                minimumMinutes: integer("min_minutes"),
                maximumMinutes: integer("max_minutes"),
                maximumAgeDays: integer("max_age_days"),
                sort: sort,
                limit: integer("limit")
            )
        }
    }

    // MARK: - Scripts

    /// One call a reply, so the time from a reply to the next request is that tool's cost.
    private struct Script {
        let responses: [Result<AnalysisHTTPResponse, AnalysisHTTPFailure>]
        let labels: [String]

        init(_ evaluationCase: PlaylistBuilderEvaluationCaseFile.Case, provider: AnalysisProvider) throws {
            var steps: [(label: String, response: AnalysisHTTPResponse)] = []
            var requests = 0
            func call(_ tool: PlaylistBuilderTool, _ arguments: String) {
                steps.append((tool.rawValue, AnalysisUITestConversationScript.reply(provider: provider, calls: [(tool.rawValue, arguments)])))
            }
            func end(_ text: String) {
                steps.append(("end", AnalysisUITestConversationScript.reply(provider: provider, text: text)))
                requests += 1
            }
            switch evaluationCase.script {
            case "timing"?:
                // Every tool once over two requests, inside the shipped turn and tool-call caps.
                call(.listShows, "{}")
                call(.listEpisodes, #"{"detail":"snippets","limit":100}"#)
                call(.searchEpisodes, #"{"query":"the","limit":100}"#)
                call(.getEpisodes, #"{"ids":["e1","e2","e3","e4","e5"]}"#)
                call(.listPlaylists, "{}")
                end("Every tool has run once.")
                call(.proposeSmartPlaylist, #"{"name":"Timed Smart","note":"One of each kind.","state":"unplayed","sort":"newest","limit":25}"#)
                call(.proposePlaylist, #"{"name":"Timed Manual","note":"One of each kind.","episodes":["e1","e2","e3"]}"#)
                end("One of each kind is proposed.")
            case "search-and-read"?:
                guard let search = evaluationCase.scriptSearch, !search.isEmpty else {
                    throw InputError.unknownScript
                }
                call(.searchEpisodes, JSONWriter.string(.object(["query": .string(search), "limit": .integer(50)])))
                call(.getEpisodes, #"{"ids":["e1","e2","e3","e4","e5"]}"#)
                end("Read the first matches.")
            default:
                throw InputError.unknownScript
            }
            guard requests == evaluationCase.requests.count else {
                throw InputError.scriptDoesNotFit
            }
            responses = steps.map { .success($0.response) }
            labels = steps.map(\.label)
        }
    }

    // MARK: - Report

    private struct Report: Encodable {
        var status = "running"
        var `protocol`: Int
        var nonce: String?
        var reservation: String?
        var attempt: PlaylistBuilderEvaluationCaseFile.Attempt?
        var appStore: String?
        var transport: String?
        var systemRequestRefused: Bool?
        var provider: String?
        var bundleVersion: Int
        var deviceModel: String
        var systemVersion: String
        var startedAt: Date
        var finishedAt: Date?
        var error: String?
        var cases: [CaseReport] = []
    }

    private struct CaseReport: Encodable {
        var id: String
        var library: String
        var scored: Bool
        var store: String?
        var provider: String?
        var model: String?
        var seed: SeedReport?
        var snapshotMilliseconds: Double?
        var requests: [RequestReport] = []
        var steps: [StepReport] = []
        var drafts: [DraftReport] = []
        var markerDelivered: Bool?
        var forwardedBytes = 0
        var requestsRefusedOffModel = 0
        var requestsRefusedOverBudget = 0
        var toolErrorsForwarded = 0
        var dispatchesInFlight = 0
        var dispatches: [DispatchReport] = []
        var summary: PlaylistBuilderRunSummary?
        var error: String?

        mutating func fill(
            session: PlaylistBuilderSession,
            timings: [Int: StepTiming],
            adapter: PlaylistBuilderAppLibrary,
            refs: FixtureRefs,
            marker: String?,
            tally: PlaylistBuilderEvaluationProviderClient.Tally
        ) {
            steps = session.steps.map { StepReport($0, timing: timings[$0.id]) }
            drafts = session.drafts.map { DraftReport($0, refs: refs, adapter: adapter, marker: marker) }
            record(tally, marker: marker)
        }

        mutating func record(_ tally: PlaylistBuilderEvaluationProviderClient.Tally, marker: String?) {
            markerDelivered = marker == nil ? nil : tally.markerDelivered
            forwardedBytes = tally.forwardedBytes
            requestsRefusedOffModel = tally.refusedOffModel
            requestsRefusedOverBudget = tally.refusedOverBudget
            toolErrorsForwarded = tally.toolErrorsForwarded
            dispatchesInFlight = tally.dispatches.count(where: { !$0.isAnswered })
            dispatches = tally.dispatches.map(DispatchReport.init)
        }
    }

    private struct SeedReport: Encodable {
        var shows: Int
        var fixtureEpisodes: Int
        var feedRequestsRefused: Int
        var importMilliseconds: Double
        var join: JoinReport
        var loadedEpisodes: Int
        var progressRows: Int
        var playlists: Int
        var playlistsSkipped: Int
        var indexMilliseconds: Double
        var milliseconds: Double = 0
    }

    private struct JoinReport: Encodable {
        var fixtureKeysMatchedOnce: Int
        var fixtureKeysUnmatched: Int
        var fixtureKeysMatchedMoreThanOnce: Int
        var appEpisodes: Int
        var appEpisodesWithoutFixtureKey: Int

        var isOneToOne: Bool {
            fixtureKeysUnmatched == 0 && fixtureKeysMatchedMoreThanOnce == 0
        }
    }

    private struct RequestReport: Encodable {
        var ending: String
        var detail: String?
        var continues: Bool
        var canContinue: Bool
        var elapsedMilliseconds: Double
        var draftsStanding: Int
        var madeDraft: Bool
        var madeDraftHandles: [String]
        /// The session's billed totals when this request ended.
        var inputTokens: Int?
        var outputTokens: Int?
        var exchanges: [ExchangeReport]
    }

    /// Times are from the request's start. `served` names what a scripted reply held.
    private struct ExchangeReport: Encodable {
        var served: String?
        var status: Int?
        var failure: String?
        var requestBytes: Int
        var startMilliseconds: Double
        var endMilliseconds: Double?

        init(_ dispatch: PlaylistBuilderEvaluationProviderClient.Dispatch, served: String?, since start: ContinuousClock.Instant) {
            self.served = served
            status = dispatch.status
            failure = dispatch.failure.map(PlaylistBuilderEvaluationRunner.failureName)
            requestBytes = dispatch.requestBytes
            startMilliseconds = PlaylistBuilderEvaluationRunner.milliseconds(from: start, to: dispatch.start)
            endMilliseconds = dispatch.end.map { PlaylistBuilderEvaluationRunner.milliseconds(from: start, to: $0) }
        }
    }

    private struct DispatchReport: Encodable {
        var requestBytes: Int
        var answered: Bool
        var status: Int?
        var failure: String?
        var usage: AnalysisBilledUsage?
        var counted: AnalysisBilledUsage

        init(_ dispatch: PlaylistBuilderEvaluationProviderClient.Dispatch) {
            requestBytes = dispatch.requestBytes
            answered = dispatch.isAnswered
            status = dispatch.status
            failure = dispatch.failure.map(PlaylistBuilderEvaluationRunner.failureName)
            usage = dispatch.usage
            counted = dispatch.counted
        }
    }

    /// When the runner first saw a step, and first saw it no longer running, from its request's start.
    private struct StepTiming {
        var request: Int
        var startMilliseconds: Double
        var finishMilliseconds: Double?
    }

    private struct StepReport: Encodable {
        var tool: String?
        var state: String
        var rows: Int?
        var total: Int?
        var searched = false
        var namedShows = 0
        var listeningState: String?
        var publishedAfter: String?
        var publishedBefore: String?
        var minimumMinutes: Int?
        var maximumMinutes: Int?
        var isLaterPage = false
        var namesDraft = false
        /// The request whose start the two times count from.
        var request: Int?
        var startMilliseconds: Double?
        var finishMilliseconds: Double?

        init(_ step: PlaylistBuilderStep, timing: StepTiming?) {
            switch step.kind {
            case .note:
                tool = nil
            case .tool(let call):
                tool = call.tool.rawValue
                request = timing?.request
                startMilliseconds = timing?.startMilliseconds
                finishMilliseconds = timing?.finishMilliseconds
                searched = call.search != nil
                namedShows = call.showTitles?.count ?? 0
                listeningState = call.state?.rawValue
                publishedAfter = call.publishedAfter?.iso
                publishedBefore = call.publishedBefore?.iso
                minimumMinutes = call.minimumMinutes
                maximumMinutes = call.maximumMinutes
                isLaterPage = call.isLaterPage
                namesDraft = call.draftName != nil
            }
            switch step.state {
            case .running:
                state = "running"
            case .finished(let rows, let total):
                state = "finished"
                self.rows = rows
                self.total = total
            case .refused:
                state = "refused"
            }
        }
    }

    private struct DraftReport: Encodable {
        var id: String
        var kind: String
        var lostListenerEdits: Bool
        var nameHasMarker: Bool?
        var episodes: [DraftEpisodeReport]?
        var rule: RuleReport?
        var namedShows: Bool?
        var matchesNow: Int?

        init(_ draft: PlaylistBuilderSessionDraft, refs: FixtureRefs, adapter: PlaylistBuilderAppLibrary, marker: String?) {
            id = draft.id
            lostListenerEdits = draft.lostListenerEdits
            nameHasMarker = marker.map { draft.name.range(of: $0, options: .caseInsensitive) != nil }
            switch draft.content {
            case .manual(let episodes):
                kind = "manual"
                self.episodes = episodes.map { episode in
                    DraftEpisodeReport(
                        adapter.row(episode, about: nil),
                        ref: refs.episodes[PlaylistBuilderEpisodeRef(podcastID: episode.podcastID, episodeID: episode.episodeID)]
                    )
                }
            case .smart(let rule, let namedShows, let matchesNow):
                kind = "smart"
                self.rule = RuleReport(rule, refs: refs)
                self.namedShows = namedShows
                self.matchesNow = matchesNow
            }
        }
    }

    private struct DraftEpisodeReport: Encodable {
        var row: Int?
        var evalKey: String?
        var date: String?
        var durationSeconds: Double?
        var minutes: Double?
        var state: String

        init(_ row: PlaylistBuilderAppLibrary.Row, ref: FixtureRef?) {
            self.row = ref?.row
            evalKey = ref?.evalKey
            date = row.day?.iso
            durationSeconds = row.durationSeconds
            minutes = row.durationSeconds.map { $0 / 60 }
            state = row.state.rawValue
        }
    }

    private struct RuleReport: Encodable {
        var shows: [FixtureRef?]?
        var priorityShows: [FixtureRef?]?
        var status: String
        var downloadedOnly: Bool
        var minimumMinutes: Int?
        var maximumMinutes: Int?
        var maximumAgeDays: Int?
        var sortOrder: String
        var limit: Int?

        init(_ rule: PlaylistRule, refs: FixtureRefs) {
            shows = rule.podcastIDs?.map { refs.shows[$0] }
            priorityShows = rule.priorityPodcastIDs?.map { refs.shows[$0] }
            status = rule.status.rawValue
            downloadedOnly = rule.downloadedOnly
            minimumMinutes = rule.minimumMinutes
            maximumMinutes = rule.maximumMinutes
            maximumAgeDays = rule.maximumAgeDays
            sortOrder = rule.sortOrder.rawValue
            limit = rule.limit
        }
    }
}
#endif
