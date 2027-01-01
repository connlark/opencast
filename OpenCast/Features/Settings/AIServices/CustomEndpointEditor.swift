import Foundation
import Observation
import OpenCastAnalysisProviders

@Observable
final class CustomEndpointEditor {
    var draft = CustomEndpointDraft() {
        didSet {
            if oldValue != draft {
                invalidate()
            }
        }
    }
    private(set) var result: AnalysisKeyTestResult?
    private(set) var message: String?
    private(set) var isLoaded = false
    var autoSkip = false {
        didSet {
            if autoSkip != oldValue {
                hasSkipAnswer = true
            }
        }
    }
    private var hasSkipAnswer = false
    private var savedEndpointID: UUID?
    private var savedAutoSkip = false
    private var testing: Task<Void, Never>?
    private var liveTask: Task<Void, Never>?
    var sample = CustomEndpointSample.orbitReport {
        didSet {
            if sample != oldValue {
                cancelLiveTest()
                liveResult = nil
            }
        }
    }
    private(set) var liveResult: CustomAnalysisLiveTestResult?
    var isRunningLiveTest: Bool { liveTask != nil }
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
            savedAutoSkip = keys.customAutoSkipEnabled
            autoSkip = savedAutoSkip
            hasSkipAnswer = false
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

    func savesAfterTest(syncChanged: Bool, needsTest: Bool) -> Bool {
        guard canTest, !canSave(syncChanged: syncChanged, needsTest: needsTest) else { return false }
        return !canChangeSkips(needsTest: needsTest) || syncChanged || autoSkip != savedAutoSkip
    }

    var asksAboutSkips: Bool { tested != nil && !autoSkip && !hasSkipAnswer }

    func answerSkips(_ skips: Bool) {
        autoSkip = skips
        hasSkipAnswer = true
    }

    func test(using appModel: OpenCastAppModel, then onAccepted: (@MainActor () -> Void)? = nil) {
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
                result = .accepted
                onAccepted?()
            case .failure(let failure):
                result = .failed(failure)
            }
        }
    }

    func cancelTest() {
        testing?.cancel()
        testing = nil
    }

    private var liveTestEndpoint: CustomAnalysisEndpoint? { tested ?? saved }

    var liveTestThinking: LocalizedStringResource {
        guard let endpoint = liveTestEndpoint else { return "Unavailable" }
        guard endpoint.capabilities.reasoningEffort else { return "Server Default" }
        return CustomEndpointDraft.thinkingLevels.first { $0.value == endpoint.thinking }?.title ?? "Unavailable"
    }

    func canRunLiveTest(needsTest: Bool) -> Bool {
        if case .failed = result { return false }
        return message == nil && !isRunningLiveTest && canChangeSkips(needsTest: needsTest)
    }

    func runLiveTest(using appModel: OpenCastAppModel) {
        let keys = appModel.analysisKeys
        guard canRunLiveTest(needsTest: keys.customEndpointNeedsTest),
              stillCurrent(in: keys), let endpoint = liveTestEndpoint else { return }
        let storage = keys.storage
        let original = saved?.credential.digest
        let approval = savedEndpointID
        let tester = appModel.analysisKeyTester
        let snapshot = appModel.analysisPolicy.snapshot
        liveResult = nil
        liveTask = Task {
            do {
                let input = try await sample.request()
                try Task.checkCancellation()
                let response = try await tester.liveTestCustom(endpoint, snapshot: snapshot, input: input) {
                    guard !Task.isCancelled, let current = try? storage.storedCustomEndpoint(),
                          current.key?.digest == original, current.approval?.id == approval
                    else { return AnalysisKeyPresenceGuardTransport.refusal }
                    return nil
                }
                guard !Task.isCancelled else { return }
                if stillCurrent(in: keys) { liveResult = response }
            } catch {
                guard !Task.isCancelled else { return }
                message = "Couldn’t run the sample."
            }
            liveTask = nil
        }
    }

    func cancelLiveTest() {
        liveTask?.cancel()
        liveTask = nil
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
            if autoSkip, !keys.customAutoSkipEnabled, let endpoint = tested ?? saved {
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
                  keys.customAutoSkipEnabled == savedAutoSkip else {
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
        hasSkipAnswer = false
        savedAutoSkip = false
        draft = CustomEndpointDraft()
        isLoaded = false
    }

    private func invalidate() {
        cancelLiveTest()
        liveResult = nil
        testing?.cancel()
        testing = nil
        tested = nil
        result = nil
        message = nil
    }
}
