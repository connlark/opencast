import Foundation
import Observation
import OpenCastAnalysisProviders

@Observable
final class CustomEndpointEditor {
    var draft = CustomEndpointDraft() {
        didSet {
            if oldValue != draft {
                invalidate()
                autoSkip = false
            }
        }
    }
    private(set) var result: AnalysisKeyTestResult?
    private(set) var message: String?
    private(set) var isLoaded = false
    var autoSkip = false
    private var savedEndpointID: UUID?
    private var savedAutoSkip = false
    private var testing: Task<Void, Never>?
    private var saved: CustomAnalysisEndpoint?
    private var tested: CustomAnalysisEndpoint?

    var isTesting: Bool { testing != nil }
    var canTest: Bool {
        isLoaded && !isTesting && !draft.baseURL.isEmpty && !draft.model.isEmpty
            && (draft.canReuseSavedKey || !draft.key.text.isEmpty)
    }

    func load(from keys: AnalysisProviderKeyStore) {
        discard()
        do {
            saved = try keys.customEndpoint()
            draft = CustomEndpointDraft(saved: saved)
            savedEndpointID = keys.customEndpointID
            savedAutoSkip = keys.customAutoSkipID != nil
            autoSkip = savedAutoSkip
            isLoaded = true
        } catch {
            message = AIServicesCopy.statusUnavailable
        }
    }

    func canChangeSkips(needsTest: Bool) -> Bool {
        guard isLoaded, !isTesting else { return false }
        if tested != nil { return true }
        guard !needsTest, let saved,
              let current = try? draft.endpoint(reusing: saved) else { return false }
        return current.with(capabilities: saved.capabilities).credential.digest == saved.credential.digest
    }

    func canSave(syncChanged: Bool, needsTest: Bool) -> Bool {
        guard canChangeSkips(needsTest: needsTest) else { return false }
        if tested != nil { return true }
        if result != nil { return savedAutoSkip && !autoSkip && !syncChanged }
        return syncChanged || autoSkip != savedAutoSkip
    }

    func test(using appModel: OpenCastAppModel) {
        invalidate()
        guard isLoaded, stillCurrent(in: appModel.analysisKeys) else { return }
        var endpoint: CustomAnalysisEndpoint
        do {
            endpoint = try draft.endpoint(reusing: saved)
        } catch {
            message = error.localizedDescription
            return
        }
        let verifyingSync = appModel.analysisKeys.customEndpointNeedsTest
        if verifyingSync, let saved, endpoint.with(capabilities: saved.capabilities).credential.digest == saved.credential.digest {
            endpoint = saved
        }
        let tester = appModel.analysisKeyTester
        testing = Task { [endpoint] in
            let response = await tester.testCustom(endpoint)
            guard !Task.isCancelled else { return }
            testing = nil
            switch response {
            case .success(let capabilities):
                if verifyingSync, endpoint.credential.digest == saved?.credential.digest, capabilities != endpoint.capabilities {
                    message = "This server no longer accepts the saved settings. Review the model and headers before testing again."
                    return
                }
                tested = endpoint.with(capabilities: capabilities)
                if tested?.credential.digest != saved?.credential.digest { autoSkip = false }
                result = .accepted
            case .failure(let failure):
                result = .failed(failure)
            }
        }
    }

    func save(to keys: AnalysisProviderKeyStore, syncs: Bool) -> Bool {
        guard isLoaded, stillCurrent(in: keys) else { return false }
        if savedAutoSkip, !autoSkip, let saved {
            guard saveSkips(to: keys, for: saved) else { return false }
            savedAutoSkip = false
        }
        do throws(AnalysisProviderKeyStoreError) {
            if let tested {
                try keys.save(tested, syncs: syncs)
            } else if keys.presence(for: .custom) != .saved(synced: syncs) {
                try keys.setSyncs(syncs, provider: .custom)
            }
            if autoSkip, keys.customAutoSkipID == nil, let endpoint = tested ?? saved {
                return saveSkips(to: keys, for: endpoint)
            }
            return true
        } catch {
            if error.savedLocallyLeavingSyncedCopy(syncs: syncs) {
                load(from: keys)
                message = AIServicesCopy.syncOffIncomplete
            } else if error.savedSyncedLeavingLocalCopy(syncs: syncs) {
                load(from: keys)
                message = "The synced copy was saved, but this device still has a local key. Check the endpoint before trying again."
            } else if error == .customEndpointNeedsTest {
                message = AIServicesCopy.customEndpointNeedsTest
            } else {
                message = AIServicesCopy.saveFailed
            }
            return false
        }
    }

    private func saveSkips(to keys: AnalysisProviderKeyStore, for endpoint: CustomAnalysisEndpoint) -> Bool {
        do {
            try keys.setCustomAutoSkip(autoSkip, for: endpoint)
            return true
        } catch {
            load(from: keys)
            message = "Couldn't save the automatic skip setting. Check the switch and try again."
            return false
        }
    }

    private func stillCurrent(in keys: AnalysisProviderKeyStore) -> Bool {
        do {
            guard try keys.customEndpoint()?.credential.digest == saved?.credential.digest,
                  keys.customEndpointID == savedEndpointID,
                  (keys.customAutoSkipID != nil) == savedAutoSkip else {
                discard()
                message = "The saved endpoint changed. Reopen Custom Endpoint to review it."
                return false
            }
            return true
        } catch {
            message = AIServicesCopy.statusUnavailable
            return false
        }
    }

    func discard() {
        invalidate()
        saved = nil
        savedEndpointID = nil
        autoSkip = false
        savedAutoSkip = false
        draft = CustomEndpointDraft()
        isLoaded = false
    }

    private func invalidate() {
        testing?.cancel()
        testing = nil
        tested = nil
        result = nil
        message = nil
    }
}
