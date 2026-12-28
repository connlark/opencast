import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import Security
import Synchronization

/// `kSecAttrSynchronizable` is part of the primary key, so both forms can exist at once. Each
/// mutation writes one form before it deletes the other. Deleting the synced form deletes it on
/// every device, so only a sync-off of the key in use or a confirmed Remove may delete it.
nonisolated struct KeychainAnalysisProviderKeyStorage: AnalysisProviderKeyStoring {
    static let defaultService = "com.connor.opencast.analysis-provider-keys"

    private static let customTestAccount = "custom.tested"

    typealias Fault = @Sendable (AnalysisProviderKeyStoreError.Operation, _ synchronizable: Bool) -> OSStatus?

    private enum Form {
        case local
        case synced
    }

    /// Process-wide, so no reader sees a half-applied mutation. Other processes and iCloud Keychain
    /// are not excluded: a synced item they replace mid-mutation is deleted with it.
    private static let lock = Mutex(())

    private let service: String
    private let fault: Fault?

    init(service: String = KeychainAnalysisProviderKeyStorage.defaultService, fault: Fault? = nil) {
        self.service = service
        self.fault = fault
    }

    func save(_ key: AnalysisProviderKey, provider: AnalysisProvider, syncs: Bool) throws(AnalysisProviderKeyStoreError) {
        try serialized { () throws(AnalysisProviderKeyStoreError) in
            let before = try resolved(provider)?.form
            try key.withData { (data: Data) throws(AnalysisProviderKeyStoreError) in
                if provider == .custom { _ = try decodeKey(data, provider: provider, synced: syncs) }
                try write(data, account: provider.rawValue, synchronizable: syncs)
            }
            if syncs {
                try delete(account: provider.rawValue, synchronizable: false)
            } else if before == .synced {
                try delete(account: provider.rawValue, synchronizable: true)
            }
        }
    }

    func key(for provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) -> AnalysisProviderKey? {
        let item = try serialized { () throws(AnalysisProviderKeyStoreError) in
            try resolved(provider)
        }
        guard let item else {
            return nil
        }
        return try decodeKey(item.data, provider: provider, synced: item.form == .synced)
    }

    func storedCustomEndpoint() throws(AnalysisProviderKeyStoreError) -> StoredCustomEndpoint {
        try serialized { () throws(AnalysisProviderKeyStoreError) in
            let item = try resolved(.custom)
            let settings = try read(Self.customTestAccount, synchronizable: false).flatMap {
                try? JSONDecoder().decode(CustomEndpointSettings.self, from: $0)
            }
            return try resolveCustomEndpoint(
                data: item?.data, synced: item?.form == .synced, settings: settings, replace: writeCustomSettings
            )
        }
    }

    func setCustomSettings(_ settings: CustomEndpointSettings?) throws(AnalysisProviderKeyStoreError) {
        try serialized { () throws(AnalysisProviderKeyStoreError) in
            try writeCustomSettings(settings)
        }
    }

    private func writeCustomSettings(_ settings: CustomEndpointSettings?) throws(AnalysisProviderKeyStoreError) {
        if let settings {
            guard let data = try? JSONEncoder().encode(settings) else { throw .unreadable }
            try write(data, account: Self.customTestAccount, synchronizable: false)
        } else {
            try delete(account: Self.customTestAccount, synchronizable: false)
        }
    }

    func remove(provider: AnalysisProvider, includingSyncedCopy: Bool) throws(AnalysisProviderKeyStoreError) {
        try serialized { () throws(AnalysisProviderKeyStoreError) in
            // The synced copy first: if that fails, this device still holds
            // the key it showed, never another device's.
            if includingSyncedCopy {
                try delete(account: provider.rawValue, synchronizable: true)
            }
            try delete(account: provider.rawValue, synchronizable: false)
        }
    }

    func setSyncs(_ syncs: Bool, provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) {
        try serialized { () throws(AnalysisProviderKeyStoreError) in
            guard let current = try resolved(provider) else {
                throw .notSaved
            }
            guard (current.form == .synced) != syncs else {
                return
            }
            if provider == .custom { _ = try decodeKey(current.data, provider: provider, synced: true) }
            try write(current.data, account: provider.rawValue, synchronizable: syncs)
            try delete(account: provider.rawValue, synchronizable: !syncs)
        }
    }

    func removeSyncedCopy(provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) {
        try serialized { () throws(AnalysisProviderKeyStoreError) in
            guard try read(provider.rawValue, synchronizable: false) != nil else {
                throw .notSaved
            }
            try delete(account: provider.rawValue, synchronizable: true)
        }
    }

    func presence(for provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) -> AnalysisKeyPresence {
        let form = try serialized { () throws(AnalysisProviderKeyStoreError) in
            try resolved(provider)?.form
        }
        switch form {
        case .local: return .saved(synced: false)
        case .synced: return .saved(synced: true)
        case nil: return AnalysisKeyPresence.none
        }
    }

    func syncedCopyExists(for provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) -> Bool {
        try serialized { () throws(AnalysisProviderKeyStoreError) in
            try read(provider.rawValue, synchronizable: true) != nil
        }
    }

    // MARK: - Reads

    /// An unreadable local item throws rather than falling back to a synced key this device did
    /// not choose.
    private func resolved(_ provider: AnalysisProvider) throws(AnalysisProviderKeyStoreError) -> (form: Form, data: Data)? {
        if let local = try read(provider.rawValue, synchronizable: false) {
            return (.local, local)
        }
        if let synced = try read(provider.rawValue, synchronizable: true) {
            return (.synced, synced)
        }
        return nil
    }

    private func read(_ account: String, synchronizable: Bool) throws(AnalysisProviderKeyStoreError) -> Data? {
        var query = baseQuery(account, synchronizable: synchronizable)
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = perform(.read, synchronizable: synchronizable) {
            SecItemCopyMatching(query as CFDictionary, &result)
        }
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw .keychain(operation: .read, status: status)
        }
        guard let data = result as? Data else {
            throw .unreadable
        }
        return data
    }

    // MARK: - Writes

    /// The second add covers an item deleted between the add and the update. Any failure throws,
    /// so the caller never deletes the other form without this one in place.
    private func write(_ data: Data, account: String, synchronizable: Bool) throws(AnalysisProviderKeyStoreError) {
        let itemQuery = baseQuery(account, synchronizable: synchronizable)
        let accessibility = Self.accessibility(synchronizable: synchronizable)
        var addition = itemQuery
        addition[kSecValueData] = data
        addition[kSecAttrAccessible] = accessibility
        let addStatus = perform(.add, synchronizable: synchronizable) {
            SecItemAdd(addition as CFDictionary, nil)
        }
        if addStatus == errSecSuccess {
            return
        }
        guard addStatus == errSecDuplicateItem else {
            throw .keychain(operation: .add, status: addStatus)
        }
        let update: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: accessibility]
        let updateStatus = perform(.update, synchronizable: synchronizable) {
            SecItemUpdate(itemQuery as CFDictionary, update as CFDictionary)
        }
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw .keychain(operation: .update, status: updateStatus)
        }
        let retryStatus = perform(.add, synchronizable: synchronizable) {
            SecItemAdd(addition as CFDictionary, nil)
        }
        guard retryStatus == errSecSuccess else {
            throw .keychain(operation: .add, status: retryStatus)
        }
    }

    private func delete(account: String, synchronizable: Bool) throws(AnalysisProviderKeyStoreError) {
        let query = baseQuery(account, synchronizable: synchronizable)
        let status = perform(.delete, synchronizable: synchronizable) {
            SecItemDelete(query as CFDictionary)
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw .keychain(operation: .delete, status: status)
        }
    }

    private static func accessibility(synchronizable: Bool) -> CFString {
        synchronizable ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }

    private func baseQuery(_ account: String, synchronizable: Bool) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: synchronizable,
        ]
    }

    private func perform(
        _ operation: AnalysisProviderKeyStoreError.Operation,
        synchronizable: Bool,
        _ call: () -> OSStatus
    ) -> OSStatus {
        if let status = fault?(operation, synchronizable) {
            return status
        }
        return call()
    }

    private func serialized<Result>(
        _ body: () throws(AnalysisProviderKeyStoreError) -> Result
    ) throws(AnalysisProviderKeyStoreError) -> Result {
        let outcome: Swift.Result<Result, AnalysisProviderKeyStoreError> = Self.lock.withLock { _ in
            do throws(AnalysisProviderKeyStoreError) {
                return .success(try body())
            } catch {
                return .failure(error)
            }
        }
        return try outcome.get()
    }
}

nonisolated extension KeychainAnalysisProviderKeyStorage: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "KeychainAnalysisProviderKeyStorage(<redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}
