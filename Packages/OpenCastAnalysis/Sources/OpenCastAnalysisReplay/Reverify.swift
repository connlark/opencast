import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders

/// Checks the recordings of finished playlists runs against keys their own run did not hold,
/// replacing each string that matches with the recorder's marker, in place.
struct Reverify {
    let arguments: Arguments

    func run() throws -> JSONValue {
        let verifiers = try (try arguments.required("key-files")).split(separator: ",").map { path -> SecretVerifier in
            guard let key = AnalysisProviderKey(try String(contentsOfFile: String(path), encoding: .utf8)) else {
                throw AnalysisReplay.InputError(description: "empty key file")
            }
            return key.verifier
        }
        let root = URL(filePath: try arguments.required("root"), directoryHint: .isDirectory)
        var runs = 0
        var changedRuns = 0
        var rewritten = 0
        var replaced = 0
        let outcomes = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects ?? [])
            .compactMap { $0 as? URL }
            .filter { $0.lastPathComponent == "outcome.json" }
            .sorted { $0.path < $1.path }
        for outcome in outcomes {
            let directory = outcome.deletingLastPathComponent()
            guard (try? readJSON(outcome.path(percentEncoded: false)))?["feature"]?.stringValue == "playlist_builder" else { continue }
            runs += 1
            let exchanges = (try? FileManager.default.contentsOfDirectory(at: directory.appending(path: "exchanges"), includingPropertiesForKeys: nil)) ?? []
            let own = ["request.json", "transcript.json", "drafts.json", "probe.json"].map { directory.appending(path: $0) }
            var added = 0
            var changed = 0
            for file in (own + exchanges).sorted(by: { $0.path < $1.path }) where file.pathExtension == "json" {
                guard let markers = try rewrite(file, verifiers: verifiers) else { continue }
                added += markers
                changed += 1
            }
            let counted = added
            if let markers = try rewrite(outcome, verifiers: verifiers, editing: { Self.adding(counted, toRedactedLeavesIn: $0) }) {
                added += markers
                changed += 1
            }
            guard changed > 0 else { continue }
            changedRuns += 1
            rewritten += changed
            replaced += added
        }
        return .object([
            "runs": .integer(runs), "runs_changed": .integer(changedRuns),
            "files_rewritten": .integer(rewritten), "strings_replaced": .integer(replaced),
        ])
    }

    /// Rewrites the file when verification changed any value or name in it, or when the whole file
    /// fails a verifier, and returns how many markers that added; `nil` leaves the file untouched.
    private func rewrite(_ file: URL, verifiers: [SecretVerifier], editing edit: (JSONValue) -> JSONValue = { $0 }) throws -> Int? {
        guard let value = try? readJSON(file.path(percentEncoded: false)), !PlaylistsRun.Writer.isMarker(value) else { return nil }
        var verified = edit(value)
        for verifier in verifiers { verified = ConversationExchangeRecord.verified(verified, verifier: verifier) }
        let wholeFileClean = verifiers.allSatisfy { RedactingLogger.verifiedRecording(verified, verifier: $0).recorded }
        guard verified != value || !wholeFileClean else { return nil }
        try write(verified, to: file, verifiers: verifiers)
        return PlaylistsRun.Writer.markers(in: verified) - PlaylistsRun.Writer.markers(in: value)
    }

    private static func adding(_ leaves: Int, toRedactedLeavesIn outcome: JSONValue) -> JSONValue {
        guard leaves > 0, case .object(let members) = outcome else { return outcome }
        return .object(members.map { member in
            guard member.key == "redacted_leaves", case .number(.unsigned(let count)) = member.value else { return member }
            return JSONMember(member.key, .integer(Int(count) + leaves))
        })
    }

    private func write(_ value: JSONValue, to file: URL, verifiers: [SecretVerifier]) throws {
        var text = JSONWriter.string(value)
        for verifier in verifiers {
            let recording = RedactingLogger.verifiedRecording(value, verifier: verifier)
            guard recording.recorded else {
                text = recording.text
                break
            }
        }
        try Data((text + "\n").utf8).write(to: file)
    }
}
