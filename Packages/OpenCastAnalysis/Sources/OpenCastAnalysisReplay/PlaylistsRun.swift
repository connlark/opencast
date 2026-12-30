import CryptoKit
import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders

struct PlaylistsRun {
    typealias Engine = PlaylistBuilderRunEngine<FixtureLibrary>

    let arguments: Arguments

    func run() async throws -> JSONValue {
        let policyFiles = try PolicyFiles(directory: URL(filePath: try arguments.required("policy")))
        let duration = arguments.options["duration"] ?? "minutes"
        guard ["minutes", "seconds"].contains(duration) else {
            throw AnalysisReplay.InputError(description: "--duration must be seconds or minutes")
        }
        let exact = duration == "seconds"
        let policy = try policyFiles.policy()
        let referenceDay = try arguments.options["reference-date"].map { text throws(AnalysisReplay.InputError) -> PlaylistBuilderDay in
            guard let day = PlaylistBuilderDay(iso: text) else { throw AnalysisReplay.InputError(description: "--reference-date must be YYYY-MM-DD") }
            return day
        }
        let libraryPath = try arguments.required("library")
        let categories = arguments.options["categories"] ?? "off"
        guard ["on", "off"].contains(categories) else {
            throw AnalysisReplay.InputError(description: "--categories must be on or off")
        }
        let includesCategories = categories == "on"
        let library = try FixtureLibrary(path: libraryPath, referenceDay: referenceDay, includesCategories: includesCategories, exactDurations: exact)
        if let inspect = arguments.options["inspect"] {
            guard inspect == "yes" else { throw AnalysisReplay.InputError(description: "--inspect requires yes") }
            return try await inspectLibrary(library, policy: policy, exact: exact, categories: includesCategories)
        }

        var requests = [try arguments.required("request")]
        if let path = arguments.options["follow-ups"] {
            guard let entries = try readJSON(path).arrayValue, !entries.isEmpty,
                  entries.allSatisfy({ $0.stringValue?.isEmpty == false })
            else { throw AnalysisReplay.InputError(description: "--follow-ups must contain an array of requests") }
            requests += entries.compactMap(\.stringValue)
        }
        let live = LiveRun(arguments: arguments)
        let provider = try live.provider
        let key: AnalysisProviderKey
        do {
            key = try live.key()
        } catch {
            throw AnalysisReplay.InputError(description: "--key-file must name a readable file that holds a key")
        }
        let modelID = try arguments.required("model")
        let thinking: String? = switch arguments.options["thinking"] {
        case nil: "medium"
        case "none"?: nil
        case let level?: level
        }
        let out = URL(filePath: try arguments.required("out"), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let probe = try arguments.options["probe"].map { name throws(AnalysisReplay.InputError) -> ProbeHTTPClient.Probe in
            guard let probe = ProbeHTTPClient.Probe(rawValue: name) else {
                throw AnalysisReplay.InputError(description: "--probe must be strip-signature or count-reasoning")
            }
            return probe
        }

        let additionalVerifiers = try (arguments.options["verify-key-files"] ?? "").split(separator: ",").map { path -> SecretVerifier in
            guard let text = try? String(contentsOfFile: String(path), encoding: .utf8), let other = AnalysisProviderKey(text) else {
                throw AnalysisReplay.InputError(description: "--verify-key-files must list readable files that hold keys")
            }
            return other.verifier
        }
        guard let endpoint = AnalysisPolicyBundle.baked.providers[provider] else {
            throw AnalysisReplay.InputError(description: "no endpoint for \(provider.rawValue)")
        }
        var entry = AnalysisModelEntry.serviceAdDetection
        entry.provider = provider
        entry.modelID = modelID
        entry.label = modelID
        entry.maxOutputTokens = policy.limits.maxOutputTokens
        entry.perCallTimeoutSeconds = policy.limits.perCallTimeoutSeconds
        let maxSends = Int(arguments.options["max-sends"] ?? "") ?? policy.limits.maxTurns * requests.count
        let recorder = try RecordingHTTPClient(
            inner: URLSessionAnalysisHTTPClient(),
            directory: out,
            provider: provider,
            model: entry,
            key: key,
            hook: arguments.options["spend-hook"].map { SpendHook(executable: URL(filePath: $0)) },
            maxGenerateSends: maxSends,
            context: [
                "provider": provider.rawValue, "feature": "playlist_builder", "library": library.cut,
                "probe": probe?.rawValue ?? "", "out": out.lastPathComponent,
                "thinking": thinking ?? "none", "duration": duration, "categories": categories,
            ],
            recordsConversation: true,
            additionalVerifiers: additionalVerifiers
        )
        let prober = probe.map { ProbeHTTPClient(inner: recorder, probe: $0, endpoint: endpoint) }
        let sends = ConversationSendLog()
        let keyFile = try arguments.required("key-file")
        let keyDigest = key.digest
        let transport = try AnalysisConversationTransport(
            provider: provider,
            endpoint: endpoint,
            key: key,
            preDispatch: {
                let current = (try? String(contentsOfFile: keyFile, encoding: .utf8)).flatMap { AnalysisProviderKey($0) }
                return current?.digest == keyDigest
                    ? nil
                    : AnalysisProviderErrorClassification(transport: .rejected(status: 0), listener: .keyRequired)
            },
            client: prober ?? recorder,
            pacer: AnalysisKeyPacing().pacer(provider: provider, key: key, maxInFlight: 1),
            observer: sends,
            logger: RedactingLogger(subsystem: nil, sink: FileLogSink(out.appending(path: "transport.log")))
        )
        let writer = Writer(directory: out, key: key, additionalVerifiers: additionalVerifiers)
        try writer.write("request.json", .object([
            "feature": .string("playlist_builder"),
            "provider": .string(provider.rawValue),
            "model": .string(modelID),
            "thinking": thinking.map(JSONValue.string) ?? .null,
            "library": .object([
                "file": .string(URL(filePath: libraryPath).lastPathComponent),
                "cut": .string(library.cut),
                "reference_date": .string(library.referenceDay.iso),
            ]),
            "categories": .bool(includesCategories),
            "duration": .string(duration),
            "probe": probe.map { .string($0.rawValue) } ?? .null,
            "max_sends": .integer(maxSends),
            "policy": policyFiles.digests,
            "requests": .array(requests.map(JSONValue.string)),
        ]))

        let engine = Engine(
            policy: policy,
            modelID: modelID,
            thinking: thinking,
            today: library.referenceDay,
            transport: DurationTransport(inner: transport, exact: exact),
            library: library
        )
        let started = ContinuousClock.now
        func elapsed() -> Double {
            let duration = started.duration(to: .now)
            return RecordingHTTPClient.milliseconds(Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18)
        }
        var transcript: [JSONValue] = []
        var results: [Engine.Result] = []
        for (index, text) in requests.enumerated() {
            for await event in await engine.run(text) {
                if let recorded = Self.json(event, exact: exact) {
                    transcript.append(.object([JSONMember("request", .integer(index)), JSONMember("seconds", .double(elapsed()))] + recorded))
                }
                if case .finished(let result) = event { results.append(result) }
            }
            guard let outcome = results.last?.outcome, outcome != .stopped else { break }
            if case .failed = outcome { break }
        }
        let seconds = elapsed()
        try writer.write("transcript.json", .array(transcript))
        let drafts = results.last?.drafts ?? []
        try writer.write("drafts.json", .object(["drafts": .array(await Self.json(drafts, library: library))]))
        if let prober { try writer.write("probe.json", .object(["probe": .string(probe?.rawValue ?? ""), "findings": .array(prober.findings)])) }

        var members = [
            JSONMember("feature", .string("playlist_builder")),
            JSONMember("provider", .string(provider.rawValue)),
            JSONMember("model", .string(modelID)),
            JSONMember("thinking", thinking.map(JSONValue.string) ?? .null),
            JSONMember("library", .string(library.cut)),
            JSONMember("outcome", .string(results.last?.outcome.name ?? "not_run")),
            JSONMember("drafts", .integer(drafts.count)),
            JSONMember("requests", .array(results.map(Self.json))),
            JSONMember("seconds", .double(seconds)),
        ]
        if let usage = results.last?.progress.usage { members.append(JSONMember("usage", Self.json(usage))) }
        if let cost = (try? readJSON(out.appending(path: "summary.json").path(percentEncoded: false)))?["cost_usd"], case .number = cost {
            members.append(JSONMember("cost_usd", cost))
        }
        if let refusal = recorder.refusal { members.append(JSONMember("send_refused", .string(refusal))) }
        let recordings = writer.tally(including: out.appending(path: "exchanges"))
        members.append(JSONMember("redacted_leaves", .integer(recordings.redactedLeaves)))
        members.append(JSONMember("suppressed_files", .integer(recordings.suppressedFiles)))
        let printed = JSONValue.object(members + [JSONMember("send_count", .integer(sends.sends.count))])
        members.append(JSONMember("sends", .array(sends.sends.map(Self.json))))
        try writer.write("outcome.json", .object(members))
        return try JSONParser.parse(key.safeRecording(printed).text)
    }

    // MARK: Policy files

    struct PolicyFiles {
        var instruction: String
        var tools: JSONValue
        var limits: JSONValue
        var digests: JSONValue

        init(directory: URL) throws {
            if directory.pathExtension == "json" {
                let text = try String(contentsOf: directory, encoding: .utf8)
                let bundle = try JSONParser.parse(text)
                guard bundle["schema_version"] == .integer(1),
                      case .number(.unsigned(let version)) = bundle["bundle_version"], version > 0,
                      let block = bundle["features"]?["playlist_builder"],
                      block["policy"] == .string("playlist_builder_v1"),
                      let prompt = block["prompt"]?.stringValue,
                      let toolsText = block["tools"]?.stringValue,
                      let limitsText = block["limits"]?.stringValue
                else { throw AnalysisReplay.InputError(description: "expected a gateway bundle with a v1 playlist builder policy") }
                instruction = prompt
                tools = try JSONParser.parse(toolsText)
                limits = try JSONParser.parse(limitsText)
                digests = .object([
                    "folder": .string("v\(version)"), "bundle_sha256": .string(Self.digest(text)),
                    "instruction_sha256": .string(Self.digest(prompt)), "tools_sha256": .string(Self.digest(toolsText)),
                    "limits_sha256": .string(Self.digest(limitsText)),
                ])
                return
            }
            func text(_ name: String) throws -> String {
                try String(contentsOf: directory.appending(path: name), encoding: .utf8)
            }
            let (instruction, tools, limits) = (try text("instruction.md"), try text("tools.json"), try text("limits.json"))
            guard let declarations = try JSONParser.parse(tools)["tools"], let caps = try JSONParser.parse(limits)["limits"] else {
                throw AnalysisReplay.InputError(description: "the policy folder needs tools.json with `tools` and limits.json with `limits`")
            }
            self.instruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            self.tools = declarations
            self.limits = caps
            digests = .object([
                "folder": .string(directory.lastPathComponent),
                "instruction_sha256": .string(Self.digest(instruction)),
                "tools_sha256": .string(Self.digest(tools)),
                "limits_sha256": .string(Self.digest(limits)),
            ])
        }

        func policy() throws -> PlaylistBuilderPolicy {
            do {
                return try PlaylistBuilderPolicy(instruction: instruction, tools: tools, limits: limits)
            } catch {
                throw AnalysisReplay.InputError(description: "the policy folder's \(error) are not valid")
            }
        }

        static func digest(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { byte in
                let hex = String(byte, radix: 16)
                return hex.count == 1 ? "0" + hex : hex
            }.joined()
        }
    }

    // MARK: Files

    /// Every string is verified alone before the file is verified whole, so a chance match with
    /// a key fragment costs one value and not the file.
    final class Writer {
        struct Tally {
            var redactedLeaves = 0
            var suppressedFiles = 0
        }

        private let directory: URL
        private let key: AnalysisProviderKey
        private let additionalVerifiers: [SecretVerifier]
        private var written = Tally()

        init(directory: URL, key: AnalysisProviderKey, additionalVerifiers: [SecretVerifier]) {
            self.directory = directory
            self.key = key
            self.additionalVerifiers = additionalVerifiers
        }

        func write(_ name: String, _ value: JSONValue) throws {
            var verified = value
            for verifier in [key.verifier] + additionalVerifiers { verified = ConversationExchangeRecord.verified(verified, verifier: verifier) }
            let recording = RecordingHTTPClient.recording(verified, key: key, leafVerifiers: [], additionalVerifiers: additionalVerifiers)
            try Data((recording.text + "\n").utf8).write(to: directory.appending(path: name))
            if recording.recorded {
                written.redactedLeaves += Self.markers(in: verified)
            } else {
                written.suppressedFiles += 1
            }
        }

        /// This run's own files plus the recorder's, read back from `exchanges`.
        func tally(including exchanges: URL) -> Tally {
            var total = written
            let files = (try? FileManager.default.contentsOfDirectory(at: exchanges, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "json" && !file.lastPathComponent.hasSuffix(".meta.json") {
                guard let value = try? readJSON(file.path(percentEncoded: false)) else { continue }
                if Self.isMarker(value) {
                    total.suppressedFiles += 1
                } else {
                    total.redactedLeaves += Self.markers(in: value)
                }
            }
            return total
        }

        static func isMarker(_ value: JSONValue) -> Bool {
            value["redacted"] == .bool(true) && value["reason"]?.stringValue != nil
        }

        static func markers(in value: JSONValue) -> Int {
            if isMarker(value) { return 1 }
            switch value {
            case .array(let values): return values.reduce(0) { $0 + markers(in: $1) }
            case .object(let members): return members.reduce(0) { $0 + markers(in: $1.value) }
            case .null, .bool, .number, .string, .unpairedSurrogateString, .unrepresentableNumber, .tooDeepContainer: return 0
            }
        }
    }

    // MARK: Records

    static func json(_ event: Engine.Event, exact: Bool) -> [JSONMember]? {
        switch event {
        case .toolStarted:
            return nil
        case .modelText(let text):
            return [JSONMember("event", .string("model_text")), JSONMember("text", .string(text))]
        case .toolFinished(let call, let output, _):
            return [
                JSONMember("event", .string("tool")),
                JSONMember("name", .string(call.name)),
                JSONMember("arguments", call.arguments),
                JSONMember("output", exact ? output : DurationTransport.minutesOnly(output)),
            ]
        case .drafted(let draft, let replacing):
            return [
                JSONMember("event", .string("draft")),
                JSONMember("handle", .string(draft.handle)),
                JSONMember("replacing", replacing.map(JSONValue.string) ?? .null),
            ]
        case .turnFinished(let progress):
            return [
                JSONMember("event", .string("turn")),
                JSONMember("sends", .integer(progress.sends)),
                JSONMember("tool_calls", .integer(progress.toolCalls)),
                JSONMember("usage", json(progress.usage)),
            ]
        case .finished(let result):
            return [JSONMember("event", .string("finished"))] + (json(result).objectMembers ?? [])
        }
    }

    static func json(_ result: Engine.Result) -> JSONValue {
        var members = [JSONMember("outcome", .string(result.outcome.name))]
        if case .failed(let failure) = result.outcome { members.append(JSONMember("failure", .string(failure.rawValue))) }
        members += [
            JSONMember("limit", result.limit.map { .string($0.rawValue) } ?? .null),
            JSONMember("sends", .integer(result.progress.sends)),
            JSONMember("tool_calls", .integer(result.progress.toolCalls)),
            JSONMember("dropped_ids", .integer(result.droppedIDs)),
            JSONMember("drafts", .array(result.drafts.map { .string($0.handle) })),
        ]
        return .object(members)
    }

    static func json(_ usage: ConversationUsage) -> JSONValue {
        .object([
            "input": .number(.unsigned(usage.input)), "cached": .number(.unsigned(usage.cached)),
            "write": .number(.unsigned(usage.write)), "output": .number(.unsigned(usage.output)),
            "reasoning": .number(.unsigned(usage.reasoning)),
        ])
    }

    static func json(_ send: ConversationSendRecord) -> JSONValue {
        var members = [
            JSONMember("turn_index", .integer(send.turnIndex)),
            JSONMember("send_index", .integer(send.sendIndex)),
            JSONMember("status", send.status.map { .integer($0) } ?? .null),
            JSONMember("finish_reason", send.finishReason.map { .string($0.rawValue) } ?? .null),
            JSONMember("failure", send.failure.map { .string($0.rawValue) } ?? .null),
            JSONMember("exchange_s", .double(RecordingHTTPClient.milliseconds(send.exchangeSeconds))),
        ]
        if let usage = send.usage {
            members.append(JSONMember("usage", json(ConversationUsage(
                input: usage.input, cached: usage.cached, write: usage.write, output: usage.output, reasoning: usage.reasoning
            ))))
        }
        return .object(members)
    }

    /// Each entry carries two references that scoring can join on, the cut's row number and the
    /// evaluation key, so one redacted value does not lose the entry.
    static func json(_ drafts: [Engine.Draft], library: FixtureLibrary) async -> [JSONValue] {
        var values: [JSONValue] = []
        for draft in drafts {
            var members = [
                JSONMember("handle", .string(draft.handle)),
                JSONMember("name", .string(draft.name)),
                JSONMember("note", .string(draft.note)),
            ]
            switch draft.content {
            case .manual(let episodes):
                members.append(JSONMember("kind", .string("manual")))
                members.append(JSONMember("episodes", .array(await library.resolved(episodes: episodes))))
            case .smart(let rule):
                members.append(JSONMember("kind", .string("smart")))
                var shows = JSONValue.null
                if let named = rule.shows { shows = .array(await library.resolved(shows: named)) }
                let priority = await library.resolved(shows: rule.priorityShows)
                var clauses = [
                    JSONMember("shows", shows),
                    JSONMember("priority_shows", .array(priority)),
                    JSONMember("state", .string(rule.state?.rawValue ?? "any")),
                ]
                clauses.append(JSONMember("min_minutes", rule.minimumMinutes.map { .integer($0) } ?? .null))
                clauses.append(JSONMember("max_minutes", rule.maximumMinutes.map { .integer($0) } ?? .null))
                clauses.append(JSONMember("max_age_days", rule.maximumAgeDays.map { .integer($0) } ?? .null))
                clauses.append(JSONMember("sort", .string(rule.sort.rawValue)))
                clauses.append(JSONMember("limit", rule.limit.map { .integer($0) } ?? .null))
                members.append(JSONMember("rule", .object(clauses)))
                let preview = await library.preview(rule, limit: 1)
                members.append(JSONMember("matches_now", .integer(preview.total)))
            }
            values.append(.object(members))
        }
        return values
    }
}
