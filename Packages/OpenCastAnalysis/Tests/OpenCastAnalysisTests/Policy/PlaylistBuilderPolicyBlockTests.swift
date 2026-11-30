import CryptoKit
import Foundation
@testable import OpenCastAnalysis
@testable import OpenCastAnalysisProviders
import Testing

/// One playlist builder row of the clamp table and where it sits in a bundle.
struct BuilderBound: Sendable, CustomTestStringConvertible {
    let field: String
    let path: [String]
    let refusal: PlaylistBuilderPolicyRefusal

    var testDescription: String { field }

    static func limit(_ key: String) -> BuilderBound {
        BuilderBound(field: "features.playlist_builder.limits.\(key)", path: ["features", "playlist_builder", "limits", key], refusal: .limitBounds)
    }

    static func entry(_ key: String) -> BuilderBound {
        BuilderBound(field: "features.playlist_builder.models.\(key)", path: ["features", "playlist_builder", "models", "1", key], refusal: .models)
    }

    static let all: [BuilderBound] = [
        .limit("max_turns"), .limit("max_tool_calls"), .limit("max_request_chars"), .limit("max_drafts"),
        .limit("list_shows_about_chars"), .limit("list_episodes_default_rows"), .limit("list_episodes_max_rows"),
        .limit("search_episodes_default_rows"), .limit("search_episodes_max_rows"), .limit("snippet_chars"),
        .limit("get_episodes_max_ids"), .limit("get_episodes_about_chars"), .limit("propose_playlist_max_episodes"),
        .limit("smart_preview_rows"), .limit("max_result_chars"), .limit("max_output_tokens"),
        .limit("per_call_timeout_seconds"), .limit("max_session_input_tokens"), .limit("list_shows_page_rows"),
        .limit("list_shows_max_result_chars"), .limit("list_playlists_page_rows"),
        .entry("max_output_tokens"), .entry("per_call_timeout_seconds"), .entry("run_budget_seconds"),
    ]
}

@Suite("Playlist builder policy block")
struct PlaylistBuilderPolicyBlockTests {
    private static func baked(setting path: [String], to value: JSONValue) throws -> AnalysisPolicyBundle {
        try AnalysisPolicyBundle.decode(PolicyTestSupport.bakedJSON(setting: [(path, value)]))
    }

    private static func expectTheRestStands(_ bundle: AnalysisPolicyBundle) throws {
        try AnalysisPolicyClamp.validate(bundle)
        #expect(bundle.features.adDetection == AnalysisPolicyBundle.baked.features.adDetection)
        #expect(bundle.features.chaptersSummary == AnalysisPolicyBundle.baked.features.chaptersSummary)
    }

    @Test("A builder limit or entry past its bound hides the builder and leaves the rest of the bundle in force", arguments: BuilderBound.all)
    func pastABound(_ bound: BuilderBound) throws {
        let range = try #require(AnalysisPolicyClamp.bounds[bound.field])
        let bundle = try Self.baked(setting: bound.path, to: .integer(Int(range.upperBound) + 1))

        try Self.expectTheRestStands(bundle)
        let block = try #require(bundle.features.playlistBuilder)
        #expect(throws: bound.refusal) { try block.builtPolicy() }
    }

    @Test("A builder block this build cannot use hides the builder and leaves the rest of the bundle in force", arguments: [
        (["features", "playlist_builder", "tools", "0", "name"], JSONValue.string("list_feeds"), PlaylistBuilderPolicyRefusal.tools),
        (["features", "playlist_builder", "tools"], .string("[{\"name\":"), .tools),
        (["features", "playlist_builder", "limits", "max_parallel_calls"], .integer(1), .limits),
        (["features", "playlist_builder", "limits", "max_drafts"], .double(2.5), .limits),
        (["features", "playlist_builder", "models", "0", "max_output_tokens"], .integer(4_096), .models),
        (["features", "playlist_builder", "prompt"], .string(String(repeating: "a", count: 65_537)), .text),
    ])
    func unusableBlock(_ path: [String], _ value: JSONValue, _ refusal: PlaylistBuilderPolicyRefusal) throws {
        let bundle = try Self.baked(setting: path, to: value)

        try Self.expectTheRestStands(bundle)
        let block = try #require(bundle.features.playlistBuilder)
        #expect(throws: refusal) { try block.builtPolicy() }
    }

    // MARK: What the model is sent

    static let geminiDone = #"{"candidates":[{"content":{"role":"model","parts":[{"text":"Here is your mix."}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":950,"candidatesTokenCount":8,"totalTokenCount":958}}"#
    static let openAIDone = #"{"id":"resp_2","status":"completed","output":[{"type":"message","id":"msg_2","status":"completed","role":"assistant","content":[{"type":"output_text","text":"Here is your mix.","annotations":[]}]}],"usage":{"input_tokens":950,"input_tokens_details":{"cached_tokens":0},"output_tokens":8,"output_tokens_details":{"reasoning_tokens":0}}}"#

    /// Every request body one scripted conversation sends: a turn of tool calls, then the answer.
    private static func bodies(
        _ policy: PlaylistBuilderPolicy,
        provider: AnalysisProvider,
        modelID: String,
        thinking: String,
        replies: [String]
    ) async throws -> [String] {
        let client = ScriptedHTTPClient(replies.map(ConversationTransportTests.answered))
        let engine = PlaylistBuilderRunEngine(
            policy: policy,
            modelID: modelID,
            thinking: thinking,
            today: try #require(PlaylistBuilderDay(year: 2026, month: 11, day: 27)),
            transport: try ConversationTransportTests.transport(provider, client),
            library: FakePlaylistLibrary(),
            clock: AnalysisFrozenClock()
        )
        _ = await PlaylistBuilderTestSupport.finish(engine, "an hour of volcano episodes")
        return client.requests.map { String(decoding: $0.body ?? Data(), as: UTF8.self) }
    }

    private static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// What both models were scored on. A change to the instruction, the tools or the limits, or to
    /// how a request is built, changes these and has to be scored again before it ships.
    static let scoredInstructionSHA256 = "f3d1c9d3f99e8062599795008db0774df67e52cb483470f4851e555b0adb3b50"

    @Test("The baked block sends each provider the bytes its model was scored on", arguments: [
        (
            AnalysisProvider.google,
            "gemini-4-hydrogen",
            [ConversationTransportTests.geminiReply, PlaylistBuilderPolicyBlockTests.geminiDone],
            ["4c7ebe86cbb3850bee97e8ba03f0e65fe589372b1ffc4d46c94750b05c3e0b3a", "367b087e1d4d33aa6f24f92bbd557bc06eb5f6b451ebc0c7f4b62b44ba23ff76"]
        ),
        (
            .openai,
            "gpt-6.1-sol",
            [ConversationTransportTests.openAIReply, PlaylistBuilderPolicyBlockTests.openAIDone],
            ["75bf35496721752fd13fd329518e6baca876dac9dfdccc0f2c92b822ea81e083", "0d2b87075460f9543a8de819c507c7bdb6fe5af8d37a3ad7f5b31e51ab8a7094"]
        ),
    ])
    func bakedBlockSendsTheScoredBytes(_ provider: AnalysisProvider, _ modelID: String, _ replies: [String], _ scoredBodies: [String]) async throws {
        let snapshot = AnalysisPolicySnapshot(bundle: .baked, source: .baked, fallbackReason: nil, lastRefreshFailure: nil)
        let block = try #require(snapshot.playlistBuilder)
        let entry = try #require(snapshot.modelEntries(for: .playlistBuilder, provider: provider).first)

        let bodies = try await Self.bodies(
            try block.builtPolicy(),
            provider: provider,
            modelID: entry.modelID,
            thinking: entry.thinking,
            replies: replies
        )

        #expect(entry.modelID == modelID)
        #expect(Self.sha256(block.prompt) == Self.scoredInstructionSHA256)
        #expect(bodies.map(Self.sha256) == scoredBodies)
    }
}
