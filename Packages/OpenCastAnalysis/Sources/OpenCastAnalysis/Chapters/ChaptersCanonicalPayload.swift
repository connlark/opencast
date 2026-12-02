public enum ChaptersCanonicalPayload {
    public static func prompt(_ request: TranscriptAnalysisRequest, policy: ChaptersSummaryPolicy) -> String {
        var text = policy.prompt
        text += "\n\n"
        text += "Policy: \(policy.policy)\n"
        text += "Episode: \(request.episodeTitle ?? "")\n"
        text += "Podcast: \(request.podcastTitle ?? "")\n"
        text += "Language: \(request.transcript.languageCode)\n"
        text += "Audio duration: \(RustFloatFormat.fixed(request.transcript.audioDuration, places: 3))s\n\n"
        text += "Segments:\n"
        for segment in request.segments {
            text += "[\(segment.id) | \(RustFloatFormat.fixed(segment.start, places: 3))-\(RustFloatFormat.fixed(segment.end, places: 3))] \(segment.text)\n"
        }
        return text
    }

    public static func payload(
        _ request: TranscriptAnalysisRequest,
        policy: ChaptersSummaryPolicy,
        maxOutputTokens: Int,
        thinking: String
    ) -> JSONValue {
        JSONValue.object([
            "contents": .array([
                .object([
                    "role": .string("user"),
                    "parts": .array([.object(["text": .string(prompt(request, policy: policy))])]),
                ]),
            ]),
            "generationConfig": .object([
                "temperature": .integer(0),
                "topP": .double(0.95),
                "maxOutputTokens": .integer(maxOutputTokens),
                "responseMimeType": .string("application/json"),
                "responseJsonSchema": JSONValue(policy.responseSchema),
                "thinkingConfig": .object(["thinkingLevel": .string(thinking)]),
            ]),
        ]).sortedKeys()
    }

    public static func baseThinking(
        modelSegmentCount: Int,
        model: AnalysisModelEntry,
        policy: ChaptersSummaryPolicy
    ) -> String {
        modelSegmentCount > ChaptersPipelineConstants.escalationSegmentCount
            ? ChaptersPipelineConstants.escalatedThinking
            : model.thinking
    }
}
