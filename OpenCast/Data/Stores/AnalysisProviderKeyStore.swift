import Foundation
import Observation
import OpenCastAnalysis
import OpenCastAnalysisProviders

@Observable
final class AnalysisProviderKeyStore {
    @ObservationIgnored let storage: any AnalysisProviderKeyStoring
    @ObservationIgnored var onCustomEndpointChange: (() -> Void)?
    @ObservationIgnored var onCustomAutoSkipChange: (() -> Void)?
    @ObservationIgnored private var customDigest: Data?
    private(set) var customEndpointID: UUID?
    private(set) var customAutoSkipID: UUID?
    private(set) var customEndpointNeedsTest = false
    private(set) var presences: [AnalysisProvider: AnalysisKeyPresence]
    private(set) var syncedCopyStatuses: [AnalysisProvider: AnalysisSyncedCopyStatus]
    private(set) var unreadProviders: Set<AnalysisProvider> = []

    /// Bumped by every mutation, so a refresh whose read started before one
    /// never publishes over the mutation's own readback.
    @ObservationIgnored private var mutationCounts: [AnalysisProvider: Int] = [:]

    init(storage: any AnalysisProviderKeyStoring) {
        self.storage = storage
        presences = Dictionary(uniqueKeysWithValues: AnalysisProvider.allCases.map { ($0, AnalysisKeyPresence.none) })
        syncedCopyStatuses = Dictionary(uniqueKeysWithValues: AnalysisProvider.allCases.map { ($0, .unknown) })
    }

    func presence(for provider: AnalysisProvider) -> AnalysisKeyPresence {
        presences[provider] ?? AnalysisKeyPresence.none
    }

    var hasSavedKey: Bool {
        presences.values.contains { $0.isSaved }
    }

    func syncedCopyStatus(_ provider: AnalysisProvider) -> AnalysisSyncedCopyStatus {
        syncedCopyStatuses[provider] ?? .unknown
    }

    func lastReadFailed(_ provider: AnalysisProvider) -> Bool {
        unreadProviders.contains(provider)
    }

    /// `unknown` counts as present: Remove then deletes any synced copy too.
    func removalScope(for provider: AnalysisProvider) -> AnalysisSyncedCopyStatus {
        if presence(for: provider) == .saved(synced: true) {
            return .present
        }
        return syncedCopyStatus(provider)
    }

    func removalIncludesSyncedCopy(_ provider: AnalysisProvider) -> Bool {
        removalScope(for: provider) != .absent
    }

    func syncedCopyBesideLocalKey(for provider: AnalysisProvider) -> Bool {
        presence(for: provider) == .saved(synced: false) && syncedCopyStatus(provider) == .present
    }

    func save(_ key: AnalysisProviderKey, provider: AnalysisProvider, syncs: Bool) throws(AnalysisProviderKeyStoreError) {
        guard provider != .custom else { throw .customEndpointNeedsTest }
        noteMutation(of: provider)
        defer { readBack(provider) }
        try storage.save(key, provider: provider, syncs: syncs)
    }

    func save(_ endpoint: CustomAnalysisEndpoint, syncs: Bool) throws(AnalysisProviderKeyStoreError) {
        guard !syncs || endpoint.baseURL.scheme == "https" else { throw .localEndpointCannotSync }
        noteMutation(of: .custom)
        defer { readBack(.custom) }
        let credential = endpoint.credential
        let digest = credential.digest
        let stored = try storage.storedCustomEndpoint()
        if stored.synced != syncs || stored.key?.digest != digest {
            try storage.save(credential, provider: .custom, syncs: syncs)
        }
        if stored.approval?.digest != digest {
            try storage.setCustomApproval(CustomEndpointApproval(digest: digest, id: UUID()))
        }
    }

    func setCustomAutoSkip(_ enabled: Bool, for endpoint: CustomAnalysisEndpoint) throws(AnalysisProviderKeyStoreError) {
        noteMutation(of: .custom)
        defer { readBack(.custom) }
        guard var approval = try storage.storedCustomEndpoint().approval,
              approval.digest == endpoint.credential.digest else { throw .customEndpointNeedsTest }
        guard approval.autoSkip != enabled else { return }
        approval.autoSkip = enabled
        try storage.setCustomApproval(approval)
    }

    func customEndpoint() throws(AnalysisProviderKeyStoreError) -> CustomAnalysisEndpoint? {
        try key(for: .custom)?.customEndpoint
    }

    func key(for provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) -> AnalysisProviderKey? {
        guard provider == .custom else { return try storage.key(for: provider) }
        return try currentCustomEndpoint().key
    }

    private func currentCustomEndpoint() throws(AnalysisProviderKeyStoreError) -> StoredCustomEndpoint {
        do throws(AnalysisProviderKeyStoreError) {
            let stored = try storage.storedCustomEndpoint()
            updateCustomEndpoint(digest: stored.key?.digest, approval: stored.approval)
            return stored
        } catch {
            updateCustomEndpoint(digest: nil, approval: nil)
            throw error
        }
    }

    func requireCustomTest(for credential: AnalysisProviderKey) throws(AnalysisProviderKeyStoreError) {
        guard try currentCustomEndpoint().approval?.digest == credential.digest else { throw .customEndpointNeedsTest }
    }

    func remove(provider: AnalysisProvider, includingSyncedCopy: Bool) throws(AnalysisProviderKeyStoreError) {
        noteMutation(of: provider)
        defer { readBack(provider) }
        if provider == .custom { try storage.setCustomApproval(nil) }
        try storage.remove(provider: provider, includingSyncedCopy: includingSyncedCopy)
    }

    func setSyncs(_ syncs: Bool, provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) {
        if provider == .custom {
            guard let key = try key(for: provider) else { throw .notSaved }
            if syncs, key.customEndpoint?.baseURL.scheme != "https" { throw .localEndpointCannotSync }
            try requireCustomTest(for: key)
        }
        noteMutation(of: provider)
        defer { readBack(provider) }
        try storage.setSyncs(syncs, provider: provider)
    }

    func removeSyncedCopy(provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) {
        noteMutation(of: provider)
        defer { readBack(provider) }
        try storage.removeSyncedCopy(provider: provider)
    }

    func refreshPresences() async {
        let countsBeforeRead = mutationCounts
        let readings = await Self.readStates(from: storage)
        for (provider, reading) in readings where mutationCounts[provider] == countsBeforeRead[provider] {
            publish(reading, for: provider)
        }
    }

    /// A `nil` presence means its read failed.
    private struct Reading: Sendable {
        var presence: AnalysisKeyPresence?
        var syncedCopy: AnalysisSyncedCopyStatus
        var customDigest: Data?
        var customApproval: CustomEndpointApproval?
    }

    @concurrent
    private static func readStates(from storage: any AnalysisProviderKeyStoring) async -> [AnalysisProvider: Reading] {
        var readings: [AnalysisProvider: Reading] = [:]
        for provider in AnalysisProvider.allCases {
            readings[provider] = read(provider, from: storage)
        }
        return readings
    }

    private nonisolated static func read(_ provider: AnalysisProvider, from storage: any AnalysisProviderKeyStoring) -> Reading {
        let syncedCopy: AnalysisSyncedCopyStatus
        if let exists = try? storage.syncedCopyExists(for: provider) {
            syncedCopy = exists ? .present : .absent
        } else {
            syncedCopy = .unknown
        }
        if provider == .custom, let stored = try? storage.storedCustomEndpoint() {
            return Reading(
                presence: stored.key == nil ? AnalysisKeyPresence.none : .saved(synced: stored.synced),
                syncedCopy: syncedCopy,
                customDigest: stored.key?.digest,
                customApproval: stored.approval
            )
        }
        return Reading(presence: try? storage.presence(for: provider), syncedCopy: syncedCopy)
    }

    /// The two reads are separate calls, so a synced key can land between them: a presence read as
    /// synced proves a synced copy, whatever the earlier read found.
    private func publish(_ reading: Reading, for provider: AnalysisProvider) {
        if provider == .custom {
            updateCustomEndpoint(digest: reading.customDigest, approval: reading.customApproval)
        }
        if let presence = reading.presence {
            if presences[provider] != presence {
                presences[provider] = presence
            }
            if provider == .custom, presence.isSaved, reading.customDigest == nil {
                unreadProviders.insert(provider)
            } else {
                unreadProviders.remove(provider)
            }
        } else {
            unreadProviders.insert(provider)
        }
        syncedCopyStatuses[provider] = reading.presence == .saved(synced: true) ? .present : reading.syncedCopy
    }

    /// Runs after failed mutations too: one can still have changed what is stored.
    private func readBack(_ provider: AnalysisProvider) {
        publish(Self.read(provider, from: storage), for: provider)
    }

    private func noteMutation(of provider: AnalysisProvider) {
        mutationCounts[provider, default: 0] += 1
    }

    private func updateCustomEndpoint(digest: Data?, approval: CustomEndpointApproval?) {
        let autoSkipID = approval?.autoSkip == true ? approval?.id : nil
        let skipChanged = customAutoSkipID != autoSkipID
        guard customDigest != digest || customEndpointID != approval?.id || skipChanged else { return }
        let replacing = customDigest != nil && customDigest != digest
        customDigest = digest
        customEndpointID = approval?.id
        customAutoSkipID = autoSkipID
        customEndpointNeedsTest = digest != nil && approval == nil
        noteMutation(of: .custom)
        if skipChanged { onCustomAutoSkipChange?() }
        if replacing { onCustomEndpointChange?() }
    }
}

extension AnalysisProviderKeyStore: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    nonisolated var description: String { "AnalysisProviderKeyStore(<redacted>)" }
    nonisolated var debugDescription: String { description }
    nonisolated var customMirror: Mirror { Mirror(self, children: []) }
}
