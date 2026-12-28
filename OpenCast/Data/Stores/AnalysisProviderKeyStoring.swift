import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders

nonisolated struct CustomEndpointSettings: Codable, Equatable, Sendable {
    var digest: Data?
    var id: UUID?
    var autoSkip = false
}

nonisolated struct StoredCustomEndpoint: Sendable {
    let key: AnalysisProviderKey?
    let synced: Bool
    let settings: CustomEndpointSettings

    var approval: CustomEndpointSettings? {
        settings.id == nil ? nil : settings
    }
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
    func setCustomSettings(_ settings: CustomEndpointSettings?) throws(AnalysisProviderKeyStoreError)
}

nonisolated extension AnalysisProviderKeyStoring {
    // Invalidate the test under the storage lock so a refresh cannot discard a newer local approval.
    func resolveCustomEndpoint(
        data: Data?, synced: Bool, settings: CustomEndpointSettings?,
        replace: (CustomEndpointSettings?) throws(AnalysisProviderKeyStoreError) -> Void
    ) throws(AnalysisProviderKeyStoreError) -> StoredCustomEndpoint {
        let untested = data != nil && settings?.autoSkip == true ? CustomEndpointSettings(autoSkip: true) : nil
        let key: AnalysisProviderKey?
        do throws(AnalysisProviderKeyStoreError) {
            if let data {
                key = try decodeKey(data, provider: .custom, synced: synced)
            } else {
                key = nil
            }
        } catch {
            if settings != untested { try replace(untested) }
            throw error
        }
        if let key, let settings, settings.id != nil, settings.digest == key.digest {
            return StoredCustomEndpoint(key: key, synced: synced, settings: settings)
        }
        if settings != untested { try replace(untested) }
        return StoredCustomEndpoint(key: key, synced: synced, settings: untested ?? CustomEndpointSettings())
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
