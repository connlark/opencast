import Foundation

/// Built from run records and playlist builder run summaries only, never an analysis record,
/// document or transcript, and every string is an enum value or passes a closed grammar: no
/// title, text, key or address may reach it.
nonisolated enum AnalysisRunsExport {
    static let formatVersion = 2
    static let maximumRuns = 200
    static let fileName = "OpenCast-AnalysisRuns.json"

    static func data(
        entries: [AnalysisRunsExportEntry],
        playlistBuilderRuns: [PlaylistBuilderRunsExportEntry] = [],
        generatedAt: Date
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(
            Envelope(
                formatVersion: formatVersion,
                generatedAt: generatedAt,
                analysisRuns: Array(entries.prefix(maximumRuns)),
                playlistBuilderRuns: Array(playlistBuilderRuns.prefix(maximumRuns))
            )
        )
    }

    static func write(
        entries: [AnalysisRunsExportEntry],
        playlistBuilderRuns: [PlaylistBuilderRunsExportEntry] = [],
        generatedAt: Date,
        to destination: URL
    ) throws -> URL {
        guard !entries.isEmpty || !playlistBuilderRuns.isEmpty else {
            throw AnalysisRunsExportError.empty
        }
        do {
            let data = try data(entries: entries, playlistBuilderRuns: playlistBuilderRuns, generatedAt: generatedAt)
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return destination
        } catch {
            throw AnalysisRunsExportError.unavailable
        }
    }

    private struct Envelope: Encodable {
        let formatVersion: Int
        let generatedAt: Date
        let analysisRuns: [AnalysisRunsExportEntry]
        let playlistBuilderRuns: [PlaylistBuilderRunsExportEntry]

        enum CodingKeys: String, CodingKey {
            case formatVersion = "format_version"
            case generatedAt = "generated_at"
            case analysisRuns = "analysis_runs"
            case playlistBuilderRuns = "playlist_builder_runs"
        }
    }
}

nonisolated enum AnalysisRunsExportError: Error, LocalizedError, Equatable {
    case empty
    case unavailable

    var errorDescription: String? {
        switch self {
        case .empty:
            "No analysis runs yet."
        case .unavailable:
            "The analysis runs export couldn’t be prepared. Try again."
        }
    }
}
