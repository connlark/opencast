import Foundation

nonisolated enum PlaylistBuilderRunSummaryStore {
    static let defaultDirectory = URL.applicationSupportDirectory
        .appending(path: "PlaylistBuilderRuns", directoryHint: .isDirectory)

    static func write(_ summary: PlaylistBuilderRunSummary, directory: URL = defaultDirectory) {
        do {
            try ensureDirectory(directory)
            try encoder.encode(summary).write(
                to: directory.appending(path: "\(summary.runID.uuidString).json", directoryHint: .notDirectory),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        } catch {
            return
        }
        prune(directory)
    }

    /// Newest first. Only `write` prunes, so an expired file can still be on disk; it is never returned.
    static func summaries(limit: Int, directory: URL = defaultDirectory) -> [PlaylistBuilderRunSummary] {
        let cutoff = retentionCutoff()
        return Array(stored(in: directory).map(\.summary).filter { $0.startedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate }.prefix(max(limit, 0)))
    }

    /// Counts the files without reading them.
    static func count(directory: URL = defaultDirectory) -> Int {
        summaryFiles(in: directory).count
    }

    static func deleteAll(directory: URL = defaultDirectory) throws {
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else {
            return
        }
        try FileManager.default.removeItem(at: directory)
    }

    private static func prune(_ directory: URL) {
        let cutoff = retentionCutoff()
        for (index, entry) in stored(in: directory).enumerated()
        where index >= AnalysisRunRecordStore.maximumRecords || entry.summary.startedAt < cutoff {
            try? FileManager.default.removeItem(at: entry.url)
        }
    }

    private static func retentionCutoff() -> Date {
        Date.now.addingTimeInterval(-AnalysisRunRecordStore.retention)
    }

    private static func summaryFiles(in directory: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }
    }

    private static func stored(in directory: URL) -> [(url: URL, summary: PlaylistBuilderRunSummary)] {
        summaryFiles(in: directory)
            .compactMap { url -> (url: URL, summary: PlaylistBuilderRunSummary)? in
                guard let data = try? Data(contentsOf: url),
                      let summary = try? decoder.decode(PlaylistBuilderRunSummary.self, from: data)
                else {
                    return nil
                }
                return (url, summary)
            }
            .sorted { $0.summary.startedAt > $1.summary.startedAt }
    }

    private static func ensureDirectory(_ directory: URL) throws {
        guard !FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else {
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = directory
        try excluded.setResourceValues(values)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
