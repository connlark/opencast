import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders

let usage = """
usage: OpenCastAnalysisReplay <command> [options]

  render   --feature ads|chapters --fixture REQUEST.json [--model ID] [--thinking LEVEL]
           The canonical payload of every window (ads) or the prepared
           request and both attempt payloads (chapters).
  validate --feature ads|chapters --request REQUEST.json --response REPLY
           [--window] [--answer | --openai]
           Parse and validate one recorded reply. REPLY is a raw Gemini
           body, with --answer a normalized answer
           {"texts": [...], "finish_reason": ..., "usage": {...}}, or with
           --openai a raw Responses body as the OpenAI transport reads it.
  run      --feature ads|chapters --fixture REQUEST.json --replies REPLIES.json
           --model MODEL [--thinking LEVEL] [--in-flight N]
           Whole-episode replay through AnalysisRunner. REPLIES maps
           "window-N" / "repair-N" (ads) or "attempt-N" (chapters) to
           {"body": "..."} or {"answer": {...}}; absent means not recorded.

  char-classes
           What the receipt tokenizer and trimming make of every Unicode
           scalar, in the shape of the ad bridge's char_classes op.

  live     --feature ads|chapters --fixture REQUEST.json --provider google|openai|custom
           --model ID [--thinking LEVEL] --key-file PATH --out DIR
           [--base-url URL] [--deny-data-collection] [--spend-hook EXECUTABLE] [--max-sends N]
           One real run through AnalysisRunner with the provider transport.
           Writes request.json, input-count.json, exchanges/ (each request
           and response as structured fields only: kind and body out;
           status, content type, Retry-After seconds, answer text, usage
           numbers and closed error fields back; never a URL, header or
           provider message; each file verified whole for every fragment of
           the key or replaced by a placeholder), transport.log and
           outcome.json under DIR. The spend
           hook is consulted before and after every exchange (reserve, then
           settle, release or ambiguous); a refused reservation is never
           sent. At most N generate requests are sent (default 16).
  key-test --provider google|openai|custom --model ID --key-file PATH --out DIR
           [--base-url URL] [--deny-data-collection] [--thinking LEVEL] [--spend-hook EXECUTABLE]
           Custom endpoints require --base-url and send a billed probe.

  playlists --library CUT.sqlite --request TEXT [--follow-ups FILE.json]
           --provider google|openai --model ID [--thinking LEVEL] --policy DIR|FILE.json
           --key-file PATH --out DIR [--spend-hook EXECUTABLE] [--max-sends N]
           [--reference-date YYYY-MM-DD] [--categories on|off] [--probe NAME]
           [--duration seconds|minutes] [--inspect yes]
           [--verify-key-files PATH[,PATH]]
           One real playlist-builder session against a fixture library cut.
           --policy accepts a gateway bundle or a directory containing
           instruction.md, tools.json and limits.json. --inspect yes needs
           only a library and policy and runs an offline tool exchange.
           FILE.json is an array of follow-up requests, sent in order while
           the session keeps answering. Writes request.json, exchanges/ (each
           turn as a projection: text, tool names, arguments and results;
           reasoning state the provider signs or encrypts only as a marker
           with its length), transcript.json, drafts.json (every entry by row
           number and evaluation key), transport.log and outcome.json. A
           string that matches a fragment of the key is replaced by a marker
           where it stands, and outcome.json counts them; --verify-key-files
           checks against other keys too, so one audit can cover runs made
           with different keys. The spend hook and
           the send cap work as for live; the cap defaults to the policy's
           turn limit for each request. --probe strip-signature sends the
           second turn without its thought signatures; --probe
           count-reasoning counts each later turn's input tokens with and
           without its reasoning items and writes probe.json.

  reproject --provider google|openai --key-file PATH --exchanges DIR --out DIR
           Rewrites exchanges recorded in the earlier form (raw bodies) as
           today's structured records, through the live recorder's own
           functions. Prints counts only.

  reverify --key-files PATH[,PATH] --root DIR
           Checks the recordings of every playlists run under DIR against
           those keys and replaces each string that matches one, where it
           stands, with the recorder's marker; the run's outcome.json count
           goes up by as many. For a key the run itself did not hold.
           Prints counts only.

  audit    --key-files PATH[,PATH] --root DIR
           Counts only: how the recorder sink treats every JSON and log file
           under DIR with those keys registered (strings and names its
           fragment check flags, files it would suppress, log lines it would
           redact). The spend hook's summary.json and budget-ledger.json
           are skipped by name. Prints no key, fragment or artifact text.

  For render, validate and run, --policy reference selects the built-in policy.
  Ads use the named model's baked effort unless --thinking overrides it.
  --thinking none omits the thinking level (ads, playlists).
"""

struct Arguments {
    var command: String
    var options: [String: String] = [:]
    var flags: Set<String> = []

    init(_ arguments: [String]) throws(AnalysisReplay.InputError) {
        guard let command = arguments.first else { throw AnalysisReplay.InputError(description: usage) }
        self.command = command
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            guard argument.hasPrefix("--") else { throw AnalysisReplay.InputError(description: "unexpected \(argument)") }
            let name = String(argument.dropFirst(2))
            if ["window", "answer", "openai", "deny-data-collection"].contains(name) {
                flags.insert(name)
                index += 1
            } else {
                guard index + 1 < arguments.count else {
                    throw AnalysisReplay.InputError(description: "missing value for \(argument)")
                }
                options[name] = arguments[index + 1]
                index += 2
            }
        }
    }

    func required(_ name: String) throws(AnalysisReplay.InputError) -> String {
        guard let value = options[name] else { throw AnalysisReplay.InputError(description: "missing --\(name)") }
        return value
    }

    func checkPolicyName() throws(AnalysisReplay.InputError) {
        let name = options["policy"] ?? "reference"
        guard name == "reference" else { throw AnalysisReplay.InputError(description: "unknown policy \(name)") }
    }

    var canonicalThinking: String? {
        let value = adPolicy.model.thinking
        return value == "none" || value == "null" ? nil : value
    }

    var adPolicy: AdDetectionAnalysisPolicy {
        let service = AdDetectionAnalysisPolicy.service
        var settings = service.settings
        if let inFlight = options["in-flight"].flatMap(Int.init) { settings.window.maxInFlight = inFlight }
        guard let google = settings.qualifiedModels.first(where: { $0.provider == .google }) else {
            fatalError("Missing baked Google ad model")
        }
        let id = options["model"] ?? google.modelID
        let entries = settings.qualifiedModels + settings.additionalModels
        var model = entries.first { $0.modelID == id } ?? service.model
        model.modelID = id
        if let level = options["thinking"] { model.thinking = level }
        return service.with(settings: settings, model: model)
    }

    var chaptersPolicy: ChaptersSummaryAnalysisPolicy {
        let service = ChaptersSummaryAnalysisPolicy.service
        guard var model = service.settings.allowedModels.first(where: { $0.provider == .google }) else {
            fatalError("Missing baked Google chapter model")
        }
        if let id = options["model"] { model.modelID = id }
        if let level = options["thinking"], level != "none" { model.thinking = level }
        return service.with(model: model)
    }
}

func readJSON(_ path: String) throws -> JSONValue {
    try JSONParser.parse(try String(contentsOfFile: path, encoding: .utf8))
}

func execute(_ arguments: Arguments) async throws -> JSONValue {
    if arguments.command == "char-classes" { return AnalysisReplay.characterClasses() }
    if arguments.command == "key-test" { return try await LiveRun(arguments: arguments).keyTest() }
    if arguments.command == "live" { return try await LiveRun(arguments: arguments).live() }
    if arguments.command == "playlists" { return try await PlaylistsRun(arguments: arguments).run() }
    if arguments.command == "audit" { return try Audit(arguments: arguments).run() }
    if arguments.command == "reproject" { return try Reproject(arguments: arguments).run() }
    if arguments.command == "reverify" { return try Reverify(arguments: arguments).run() }
    try arguments.checkPolicyName()
    let feature = try arguments.required("feature")
    guard feature == "ads" || feature == "chapters" else {
        throw AnalysisReplay.InputError(description: "unknown feature \(feature)")
    }
    switch arguments.command {
    case "render":
        let fixture = try readJSON(try arguments.required("fixture"))
        return feature == "ads"
            ? AnalysisReplay.renderAds(
                try AdAnalysisRequest(json: fixture),
                policy: arguments.adPolicy,
                canonicalThinking: arguments.canonicalThinking
            )
            : AnalysisReplay.renderChapters(try TranscriptAnalysisRequest(json: fixture), policy: arguments.chaptersPolicy)
    case "validate":
        let request = try readJSON(try arguments.required("request"))
        let path = try arguments.required("response")
        let reply: AnalysisProviderReply = if arguments.flags.contains("answer") {
            .answer(try AnalysisReplay.providerAnswer(try readJSON(path)))
        } else if arguments.flags.contains("openai") {
            .answer(OpenAIResponsesMapping.answer(fromBody: try String(contentsOfFile: path, encoding: .utf8)).answer)
        } else {
            .geminiBody(try String(contentsOfFile: path, encoding: .utf8))
        }
        return feature == "ads"
            ? AnalysisReplay.validateAds(
                try AdAnalysisRequest(json: request),
                reply: reply,
                window: arguments.flags.contains("window"),
                policy: arguments.adPolicy
            )
            : AnalysisReplay.validateChapters(
                try TranscriptAnalysisRequest(json: request),
                reply: reply,
                policy: arguments.chaptersPolicy
            )
    case "run":
        let fixture = try readJSON(try arguments.required("fixture"))
        let replies = try AnalysisReplay.replies(try readJSON(try arguments.required("replies")))
        return feature == "ads"
            ? await AnalysisReplay.runAds(
                try AdAnalysisRequest(json: fixture),
                replies: replies,
                policy: arguments.adPolicy,
                canonicalThinking: arguments.canonicalThinking
            )
            : await AnalysisReplay.runChapters(
                try TranscriptAnalysisRequest(json: fixture),
                replies: replies,
                policy: arguments.chaptersPolicy
            )
    default:
        throw AnalysisReplay.InputError(description: usage)
    }
}

do {
    let result = try await execute(try Arguments(Array(CommandLine.arguments.dropFirst())))
    FileHandle.standardOutput.write(Data((JSONWriter.string(result) + "\n").utf8))
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(64)
}
