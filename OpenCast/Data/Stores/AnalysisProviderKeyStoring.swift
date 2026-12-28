import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders

nonisolated struct CustomEndpointApproval: Codable, Sendable {
    let digest: Data
    let id: UUID
    var autoSkip = false
}

nonisolated struct StoredCustomEndpoint: Sendable {
    let key: AnalysisProviderKey?
    let synced: Bool
    let approval: CustomEndpointApproval?
}

/// Implementations never log, and no textual or reflected form of one shows a key.
nonisolated protocol AnalysisProviderKeyStoring: Sendable {
    func save(_ key: AnalysisProviderKey, provider: AnalysisProvider, syncs: Bool) throws(AnalysisProviderKeyStoreError)
    /// Read at request time; never cached by the caller beyond the call.
    func key(for provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) -> AnalysisProviderKey?
    func remove(provider: AnalysisProvider, includingSyncedCopy: Bool) throws(AnalysisProviderKeyStoreError)
    func setSyncs(_ syncs: Bool, provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError)
    /// Only while this device keeps a local key (`notSaved` otherwise), so the device is never left
    /// without one.
    func removeSyncedCopy(provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError)
    /// The key a read would return: local when it exists, else synced.
    func presence(for provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) -> AnalysisKeyPresence
    func syncedCopyExists(for provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) -> Bool
    func storedCustomEndpoint() throws(AnalysisProviderKeyStoreError) -> StoredCustomEndpoint
    func setCustomApproval(_ approval: CustomEndpointApproval?) throws(AnalysisProviderKeyStoreError)
}

nonisolated extension AnalysisProviderKeyStoring {
    // Revoke under the storage lock so a refresh cannot discard a newer local approval.
    func resolveCustomEndpoint(
        data: Data?, synced: Bool, approval: CustomEndpointApproval?,
        revoke: () throws(AnalysisProviderKeyStoreError) -> Void
    ) throws(AnalysisProviderKeyStoreError) -> StoredCustomEndpoint {
        let key: AnalysisProviderKey?
        do throws(AnalysisProviderKeyStoreError) {
            if let data {
                key = try decodeKey(data, provider: .custom, synced: synced)
            } else {
                key = nil
            }
        } catch {
            if approval != nil { try revoke() }
            throw error
        }
        if let approval, approval.digest != key?.digest {
            try revoke()
            return StoredCustomEndpoint(key: key, synced: synced, approval: nil)
        }
        return StoredCustomEndpoint(key: key, synced: synced, approval: approval)
    }

    func decodeKey(_ data: Data, provider: AnalysisProvider, synced: Bool) throws(AnalysisProviderKeyStoreError) -> AnalysisProviderKey {
        guard let text = String(data: data, encoding: .utf8), let key = AnalysisProviderKey(text) else {
            throw .unreadable
        }
        if provider == .custom {
            guard let endpoint = key.customEndpoint else { throw .unreadable }
            if synced, endpoint.baseURL.scheme != "https" { throw .localEndpointCannotSync }
        }
        return key
    }
}
