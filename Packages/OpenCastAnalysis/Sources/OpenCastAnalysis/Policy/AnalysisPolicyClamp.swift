import Foundation

/// Each maximum is a limit that was qualified, so a signed bundle may only tighten.
/// `analysis-policy.schema.json` states the same numbers.
public enum AnalysisPolicyClamp {
    /// Model-entry paths have no index: they bound every entry in the list. The playlist builder's
    /// rows are checked by `PlaylistBuilderPolicyBlock.builtPolicy()`, which refuses only that block.
    public static let bounds: [String: ClosedRange<Double>] = [
        "features.ad_detection.window.segments": 200...800,
        "features.ad_detection.window.overlap": 60...120,
        "features.ad_detection.window.max_in_flight": 1...4,
        "features.ad_detection.limits.spans_per_window": 1...32,
        "features.ad_detection.limits.max_break_seconds": 15...600,
        "features.ad_detection.limits.budget_fraction": 0...0.40,
        "features.ad_detection.limits.budget_floor_seconds": 0...600,
        "features.ad_detection.limits.evidence_words": 2...32,
        "features.ad_detection.repair.attempts": 0...1,
        "features.ad_detection.repair.feedback_bytes": 1...32_768,
        "features.ad_detection.qualified_models.max_output_tokens": 1_024...16_384,
        "features.ad_detection.qualified_models.per_call_timeout_seconds": 10...300,
        "features.ad_detection.qualified_models.run_budget_seconds": 10...600,
        "features.chapters_summary.coalescing.above_segments": 1_399...1_399,
        "features.chapters_summary.coalescing.unit_seconds": 5...5,
        "features.chapters_summary.coalescing.unit_chars": 700...700,
        "features.chapters_summary.coalescing.gap_seconds": 1.5...1.5,
        "features.chapters_summary.coalescing.max_units": 1...2_400,
        "features.chapters_summary.chapter_cap.min": 1...3,
        "features.chapters_summary.chapter_cap.seconds_per_chapter": 240...300,
        "features.chapters_summary.allowed_models.max_output_tokens": 1_024...32_768,
        "features.chapters_summary.allowed_models.per_call_timeout_seconds": 10...300,
        "features.chapters_summary.allowed_models.run_budget_seconds": 10...600,
        "features.playlist_builder.limits.max_turns": 1...8,
        "features.playlist_builder.limits.max_tool_calls": 1...9,
        "features.playlist_builder.limits.max_request_chars": 1...500,
        "features.playlist_builder.limits.max_drafts": 1...4,
        "features.playlist_builder.limits.list_shows_about_chars": 1...200,
        "features.playlist_builder.limits.list_episodes_default_rows": 1...50,
        "features.playlist_builder.limits.list_episodes_max_rows": 1...100,
        "features.playlist_builder.limits.search_episodes_default_rows": 1...25,
        "features.playlist_builder.limits.search_episodes_max_rows": 1...50,
        "features.playlist_builder.limits.snippet_chars": 1...200,
        "features.playlist_builder.limits.get_episodes_max_ids": 1...10,
        "features.playlist_builder.limits.get_episodes_about_chars": 1...700,
        "features.playlist_builder.limits.propose_playlist_max_episodes": 1...200,
        "features.playlist_builder.limits.smart_preview_rows": 1...10,
        "features.playlist_builder.limits.max_result_chars": 1...24_000,
        "features.playlist_builder.limits.max_output_tokens": 1...8_192,
        "features.playlist_builder.limits.per_call_timeout_seconds": 1...120,
        "features.playlist_builder.limits.max_session_input_tokens": 1...520_000,
        "features.playlist_builder.limits.list_shows_page_rows": 1...250,
        "features.playlist_builder.limits.list_shows_max_result_chars": 1...100_000,
        "features.playlist_builder.limits.list_playlists_page_rows": 1...50,
        "features.playlist_builder.models.max_output_tokens": 1...8_192,
        "features.playlist_builder.models.per_call_timeout_seconds": 1...120,
        "features.playlist_builder.models.run_budget_seconds": 1...960,
        "trial.lifetime_units": 0...5,
    ]

    public static let maximumPromptBytes = 65_536
    public static let maximumResponseSchemaBytes = 65_536
    public static let maximumLabelScalars = 64
    public static let maximumVersionHeaders = 8
    /// Entries per feature across both lists, counted before unknown providers are skipped.
    public static let maximumModelsPerFeature = 8
    public static let maximumCardPriceScalars = 120
    public static let maximumCardLineScalars = 90
    public static let maximumCardLines = 3

    /// Leaves the app-build comparison to the caller: the baked copy is exempt from `minAppBuild`.
    public static func validate(_ bundle: AnalysisPolicyBundle) throws(AnalysisPolicyRejection) {
        guard bundle.schemaVersion == 1 else {
            throw .unsupportedSchemaVersion(bundle.schemaVersion)
        }
        guard bundle.bundleVersion >= 1 else { throw .outOfBounds(field: "bundle_version") }
        guard bundle.minAppBuild >= 0 else { throw .outOfBounds(field: "min_app_build") }
        try validate(bundle.features.adDetection)
        try validate(bundle.features.chaptersSummary)
        try validateProviders(bundle)
        try validateTrial(bundle)
        try validateCards(bundle)
    }

    private static func validate(_ ad: AdDetectionPolicy) throws(AnalysisPolicyRejection) {
        let path = "features.ad_detection"
        try check(ad.window.segments, "\(path).window.segments")
        try check(ad.window.overlap, "\(path).window.overlap")
        guard 2 * ad.window.overlap < ad.window.segments else {
            throw .outOfBounds(field: "\(path).window.overlap")
        }
        try check(ad.window.maxInFlight, "\(path).window.max_in_flight")
        try check(ad.limits.spansPerWindow, "\(path).limits.spans_per_window")
        try check(ad.limits.maxBreakSeconds, "\(path).limits.max_break_seconds")
        try check(ad.limits.budgetFraction, "\(path).limits.budget_fraction")
        try check(ad.limits.budgetFloorSeconds, "\(path).limits.budget_floor_seconds")
        try check(ad.limits.evidenceWords, "\(path).limits.evidence_words")
        try check(ad.repair.attempts, "\(path).repair.attempts")
        try check(ad.repair.feedbackBytes, "\(path).repair.feedback_bytes")
        try validateText(policy: ad.policy, revision: ad.revision, prompt: ad.prompt, schema: ad.responseSchema, path: path)
        try validateModels(
            defaults: ad.qualifiedModels,
            additional: ad.additionalModels,
            skipped: ad.skippedModelCount,
            path: path,
            defaultsName: "qualified_models"
        )
    }

    private static func validate(_ chapters: ChaptersSummaryPolicy) throws(AnalysisPolicyRejection) {
        let path = "features.chapters_summary"
        try check(chapters.coalescing.aboveSegments, "\(path).coalescing.above_segments")
        try check(chapters.coalescing.unitSeconds, "\(path).coalescing.unit_seconds")
        try check(chapters.coalescing.unitChars, "\(path).coalescing.unit_chars")
        try check(chapters.coalescing.gapSeconds, "\(path).coalescing.gap_seconds")
        try check(chapters.coalescing.maxUnits, "\(path).coalescing.max_units")
        try check(chapters.chapterCap.min, "\(path).chapter_cap.min")
        try check(chapters.chapterCap.secondsPerChapter, "\(path).chapter_cap.seconds_per_chapter")
        try validateText(
            policy: chapters.policy,
            revision: chapters.revision,
            prompt: chapters.prompt,
            schema: chapters.responseSchema,
            path: path
        )
        try validateModels(
            defaults: chapters.allowedModels,
            additional: chapters.additionalModels,
            skipped: chapters.skippedModelCount,
            path: path,
            defaultsName: "allowed_models"
        )
    }

    static func validateModels(
        defaults: [AnalysisModelEntry],
        additional: [AnalysisModelEntry],
        skipped: Int,
        path: String,
        defaultsName: String
    ) throws(AnalysisPolicyRejection) {
        let boundsPath = "\(path).\(defaultsName)"
        var providers: Set<AnalysisProvider> = []
        for (index, entry) in defaults.enumerated() {
            let entryPath = "\(boundsPath)[\(index)]"
            guard entry.provider != .custom, providers.insert(entry.provider).inserted else {
                throw .outOfBounds(field: "\(entryPath).provider")
            }
            try validate(entry, entryPath: entryPath, boundsPath: boundsPath)
        }
        var listed = Set(defaults.map(\.identity))
        for (index, entry) in additional.enumerated() {
            let entryPath = "\(path).additional_models[\(index)]"
            guard providers.contains(entry.provider) else { throw .outOfBounds(field: "\(entryPath).provider") }
            try validate(entry, entryPath: entryPath, boundsPath: boundsPath)
            guard listed.insert(entry.identity).inserted else { throw .outOfBounds(field: "\(entryPath).model_id") }
        }
        guard defaults.count + additional.count + skipped <= maximumModelsPerFeature else {
            throw .outOfBounds(field: "\(path).additional_models")
        }
    }

    /// Additional entries are held to the bounds of their feature's default list.
    private static func validate(
        _ entry: AnalysisModelEntry,
        entryPath: String,
        boundsPath: String
    ) throws(AnalysisPolicyRejection) {
        guard isValidModelID(entry.modelID) else { throw .outOfBounds(field: "\(entryPath).model_id") }
        guard (1...maximumLabelScalars).contains(entry.label.unicodeScalars.count) else {
            throw .outOfBounds(field: "\(entryPath).label")
        }
        guard entry.provider.thinkingLevels.contains(entry.thinking) else {
            throw .outOfBounds(field: "\(entryPath).thinking")
        }
        try check(entry.maxOutputTokens, "\(boundsPath).max_output_tokens", reported: "\(entryPath).max_output_tokens")
        try check(
            entry.perCallTimeoutSeconds,
            "\(boundsPath).per_call_timeout_seconds",
            reported: "\(entryPath).per_call_timeout_seconds"
        )
        try check(entry.runBudgetSeconds, "\(boundsPath).run_budget_seconds", reported: "\(entryPath).run_budget_seconds")
        guard entry.runBudgetSeconds >= entry.perCallTimeoutSeconds else {
            throw .outOfBounds(field: "\(entryPath).run_budget_seconds")
        }
    }

    private static func validateText(
        policy: String,
        revision: String,
        prompt: String,
        schema: AnalysisPolicyJSON,
        path: String
    ) throws(AnalysisPolicyRejection) {
        guard (1...64).contains(policy.unicodeScalars.count) else { throw .outOfBounds(field: "\(path).policy") }
        guard (1...64).contains(revision.unicodeScalars.count) else { throw .outOfBounds(field: "\(path).revision") }
        guard (1...maximumPromptBytes).contains(prompt.utf8.count) else {
            throw .outOfBounds(field: "\(path).prompt")
        }
        guard case .object = schema,
              let schemaBytes = try? schema.sortedKeysData().count,
              schemaBytes <= maximumResponseSchemaBytes
        else {
            throw .outOfBounds(field: "\(path).response_schema")
        }
    }

    private static func validateProviders(_ bundle: AnalysisPolicyBundle) throws(AnalysisPolicyRejection) {
        let used = Set(bundle.features.adDetection.qualifiedModels.map(\.provider))
            .union(bundle.features.chaptersSummary.allowedModels.map(\.provider))
        for provider in used where bundle.providers[provider] == nil {
            throw .outOfBounds(field: "providers.\(provider.rawValue)")
        }
        for (provider, endpoint) in bundle.providers {
            let path = "providers.\(provider.rawValue)"
            guard let host = provider.pinnedHost else { throw .outOfBounds(field: path) }
            guard httpsHost(endpoint.baseURL) == host else {
                throw .outOfBounds(field: "\(path).base_url")
            }
            let expectedAuth: AnalysisProviderEndpoint.Auth = provider == .google ? .googleAPIKey : .bearer
            guard endpoint.auth == expectedAuth else { throw .outOfBounds(field: "\(path).auth") }
            guard isSafePath(endpoint.generatePath), namesModel(endpoint.generatePath, for: provider) else {
                throw .outOfBounds(field: "\(path).generate_path")
            }
            guard isSafePath(endpoint.countTokensPath), namesModel(endpoint.countTokensPath, for: provider) else {
                throw .outOfBounds(field: "\(path).count_tokens_path")
            }
            if let keyPage = endpoint.keyPage, !isValidKeyPage(keyPage) {
                throw .outOfBounds(field: "\(path).key_url")
            }
            if let model = endpoint.tierCheckModel, !isValidModelID(model) {
                throw .outOfBounds(field: "\(path).tier_check_model")
            }
            guard endpoint.versionHeaders.count <= maximumVersionHeaders,
                  endpoint.versionHeaders.allSatisfy(isSafeVersionHeader)
            else {
                throw .outOfBounds(field: "\(path).version_headers")
            }
        }
    }

    private static func validateTrial(_ bundle: AnalysisPolicyBundle) throws(AnalysisPolicyRejection) {
        let trial = bundle.trial
        guard let host = httpsHost(trial.endpoint), host == "opencast.mobile" || host.hasSuffix(".opencast.mobile") else {
            throw .outOfBounds(field: "trial.endpoint")
        }
        try check(trial.lifetimeUnits, "trial.lifetime_units")
        guard isValidModelID(trial.modelID) else { throw .outOfBounds(field: "trial.model") }
        for defaults in [bundle.features.adDetection.qualifiedModels, bundle.features.chaptersSummary.allowedModels] {
            guard defaults.first(where: { $0.provider == .google })?.modelID == trial.modelID else {
                throw .outOfBounds(field: "trial.model")
            }
        }
    }

    private static func validateCards(_ bundle: AnalysisPolicyBundle) throws(AnalysisPolicyRejection) {
        let ad = bundle.features.adDetection
        let chapters = bundle.features.chaptersSummary
        let listed = Set((ad.qualifiedModels + ad.additionalModels + chapters.allowedModels + chapters.additionalModels).map(\.identity))
        var seen: Set<AnalysisModelIdentity> = []
        for (index, card) in bundle.modelCards.enumerated() {
            let path = "model_cards[\(index)]"
            guard isValidModelID(card.modelID), listed.contains(card.identity), seen.insert(card.identity).inserted else {
                throw .outOfBounds(field: "\(path).model_id")
            }
            guard isValidCardText(card.price, maximumScalars: maximumCardPriceScalars) else {
                throw .outOfBounds(field: "\(path).price")
            }
            for (name, lines) in [("strengths", card.strengths), ("weaknesses", card.weaknesses)] {
                guard (1...maximumCardLines).contains(lines.count),
                      lines.allSatisfy({ isValidCardText($0, maximumScalars: maximumCardLineScalars) })
                else {
                    throw .outOfBounds(field: "\(path).\(name)")
                }
            }
        }
    }

    /// C0, DEL, C1 and the line and paragraph separators: the publisher refuses the same set.
    private static func isValidCardText(_ text: String, maximumScalars: Int) -> Bool {
        (1...maximumScalars).contains(text.unicodeScalars.count) && !text.unicodeScalars.contains { scalar in
            scalar.value <= 0x1F || (0x7F...0x9F).contains(scalar.value) || scalar.value == 0x2028 || scalar.value == 0x2029
        }
    }

    /// The model-name component is exactly `{model}`: `/{model}:<verb>`, so no other model can be
    /// written around the placeholder.
    private static func namesModel(_ path: String, for provider: AnalysisProvider) -> Bool {
        guard provider.modelInPath else { return true }
        let parts = path.components(separatedBy: "{model}")
        guard parts.count == 2, parts[0].hasSuffix("/"), parts[1].hasPrefix(":") else { return false }
        let verb = parts[1].dropFirst()
        return !verb.isEmpty && !verb.contains(where: { "/{}".contains($0) })
    }

    private static func check(_ value: Int, _ field: String, reported: String? = nil) throws(AnalysisPolicyRejection) {
        try check(Double(value), field, reported: reported)
    }

    private static func check(_ value: Double, _ field: String, reported: String? = nil) throws(AnalysisPolicyRejection) {
        guard let range = bounds[field], value.isFinite, range.contains(value) else {
            throw .outOfBounds(field: reported ?? field)
        }
    }

    /// Model ids are interpolated into request paths.
    static func isValidModelID(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2E || byte == 0x5F || byte == 0x2D
        }
    }

    /// Checks the raw text, before any `URL` normalises it.
    static func isValidKeyPage(_ raw: String) -> Bool {
        let scheme = "https://"
        guard raw.utf8.count <= 256, raw.hasPrefix(scheme) else { return false }
        let rest = raw.dropFirst(scheme.count)
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let host = rest[..<slash]
        let path = String(rest[slash...])
        let hostIsValid = !host.isEmpty && host.utf8.allSatisfy {
            ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E || $0 == 0x2D
        }
        return hostIsValid && (path.isEmpty || isSafePath(path))
    }

    static func httpsHost(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil,
              let host = components.host, !host.isEmpty,
              components.path.isEmpty || isSafePath(components.path)
        else {
            return nil
        }
        return host
    }

    static func isSafePath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= 256 && path.utf8.allSatisfy { $0 >= 0x21 && $0 < 0x7F }
            && !path.contains("..") && !path.contains("//")
            && !path.contains(where: { "?#\\@% ".contains($0) || $0.isNewline })
    }

    private static func isSafeVersionHeader(_ header: (key: String, value: String)) -> Bool {
        let forbidden: Set<String> = ["authorization", "x-goog-api-key", "x-api-key", "cookie", "host"]
        let name = header.key.lowercased()
        let nameIsToken = (1...64).contains(name.utf8.count)
            && name.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
        let valueIsPrintable = (1...256).contains(header.value.utf8.count)
            && header.value.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
        return nameIsToken && valueIsPrintable && !forbidden.contains(name)
    }
}
