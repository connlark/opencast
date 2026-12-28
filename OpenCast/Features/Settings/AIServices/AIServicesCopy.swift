import Foundation
import OpenCastAnalysis
import OpenCastAnalysisProviders

nonisolated enum AIServicesCopy {
    static let screenTitle = "AI Services"

    // MARK: Providers and features

    static func displayName(_ provider: AnalysisProvider) -> String {
        switch provider {
        case .google: "Google Gemini"
        case .openai: "OpenAI"
        case .custom: "Custom Endpoint"
        }
    }

    static func shortName(_ provider: AnalysisProvider) -> String {
        switch provider {
        case .google: "Google"
        case .openai: "OpenAI"
        case .custom: "Custom Endpoint"
        }
    }

    static func featureName(_ feature: AnalysisFeature) -> String {
        switch feature {
        case .adDetection: "Ad detection"
        case .chaptersSummary: "Chapters & Summary"
        case .playlistBuilder: "Build a Playlist"
        }
    }

    // MARK: Notice

    static let noticeOK = "OK"
    static let noticeLearnMore = "Learn More"
    static let noticeTitleFromTrialDate = "Ad detection and Chapters & Summary use your own key"

    static func noticeTitle(date: String) -> String {
        "Ad detection and Chapters & Summary are included until \(date)"
    }

    static func noticeFirstParagraph(date: String) -> String {
        "Nothing to set up. Both features work as they do today until \(date)."
    }

    static func noticeSecondParagraph(units: Int) -> String {
        "After that, every install keeps \(units.formatted()) free analyses. Beyond those, the two features use an API key for Google, OpenAI or a custom endpoint that you add in Settings › AI Services, and that provider bills you for what you use."
    }

    static func noticeBodyCountKnown(_ units: Int) -> String {
        switch units {
        case 0:
            "This install has used its free analyses. The two features now use an API key for Google, OpenAI or a custom endpoint that you add in Settings › AI Services, and that provider bills you for what you use."
        case 1:
            "This install has 1 free analysis left. After that, the two features use an API key for Google, OpenAI or a custom endpoint that you add in Settings › AI Services, and that provider bills you for what you use."
        default:
            "This install has \(units.formatted()) free analyses left. After those, the two features use an API key for Google, OpenAI or a custom endpoint that you add in Settings › AI Services, and that provider bills you for what you use."
        }
    }

    static func noticeBodyCountUnknown(units: Int) -> String {
        "Every install keeps \(units.formatted()) free analyses. After those, the two features use an API key for Google, OpenAI or a custom endpoint that you add in Settings › AI Services, and that provider bills you for what you use."
    }

    static func noticeRowBeforeTrial(date: String, units: Int) -> String {
        "Included until \(date) · then \(units.formatted()) free analyses"
    }

    static func noticeRowCountUnknown(units: Int) -> String {
        "Every install keeps \(units.formatted()) free analyses"
    }

    static func noticeRowUnitsLeft(_ units: Int) -> String {
        units == 1 ? "1 free analysis remains" : "\(units.formatted()) free analyses remain"
    }

    static let noticeRowExhausted = "Your free analyses are used"

    /// The trial start as a calendar day in UTC: midnight UTC on 1 January
    /// must not read as 31 December west of Greenwich.
    static func trialDate(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .long, time: .omitted, timeZone: .gmt))
    }

    // MARK: Screen

    static let keysHeader = "API Keys"
    static let modelsHeader = "About the Models"
    static let modelsFooter = "Prices are estimates for ad detection on a typical episode, from opencast's own testing. Your provider bills you."
    static let providerHeader = "Model"
    static let usageHeader = "Usage"
    static let providersFooter = "Ad detection and Chapters & Summary run on your device and call the provider you choose with your own key. Recap and Ask use Apple's Private Cloud Compute and need no key."
    static let providersFooterWithPlaylistBuilder = "Ad detection, Chapters & Summary and Build a Playlist run on your device and call the provider you choose with your own key. Build a Playlist needs your own Google or OpenAI key. Recap and Ask use Apple's Private Cloud Compute and need no key."

    static func providersFooterInHandoverWindow(_ footer: String, date: String) -> String {
        "\(footer) Until \(date), when Google says a Google key is on its free tier, opencast runs ad detection on its trial service instead when that service is available."
    }

    static let geminiPrivacyFootnote = "Use a key for your custom endpoint, a Google project with billing set up or an OpenAI account with credit. A key on Google's free tier is too limited for these features, and Google may use what a free-tier key sends to improve its products."
    static let noKey = "No key"
    static let keySaved = "Key saved"
    static let statusUnavailable = "Key status unavailable"

    static func status(_ presence: AnalysisKeyPresence) -> String {
        switch presence {
        case .none: noKey
        case .saved(synced: true): "Key saved · synced"
        case .saved(synced: false): "Key saved · this device"
        }
    }

    static func hubValue(hasSavedKey: Bool) -> String {
        hasSavedKey ? keySaved : noKey
    }

    // MARK: Build a Playlist consent

    static let playlistBuilderConsentHeader = "Build a Playlist"
    static let playlistBuilderConsentLine = "Build a Playlist can send library details to:"
    static let playlistBuilderConsentWithdrawFailed = "opencast couldn't save this change. Sending is off for now and may turn back on after a restart; switch it off again then."

    // MARK: Free tier

    static let freeTierCardFootnote = "Your Google key is on Google's free tier. Using opencast's trial service."

    /// The day Google answered, on the listener's own calendar.
    static func answerDay(_ date: Date) -> String {
        date.formatted(date: .long, time: .omitted)
    }

    static func freeTierMarkInHandoverWindow(day: String, date: String) -> String {
        "On \(day), Google answered that your Google key is on its free tier, which is too limited for ad detection. Until \(date), opencast runs ad detection on its trial service instead when that service is available. To use your key, set up billing for its project in Google AI Studio."
    }

    static func freeTierMark(day: String) -> String {
        "On \(day), Google answered that your Google key is on its free tier, which is too limited for ad detection. To use your key, set up billing for its project in Google AI Studio."
    }

    // MARK: Usage

    static let usageFooter = "Usage is counted on your device from provider responses. Your provider's dashboard is the bill."
    static let usageEmpty = "No runs yet"

    static func usageLastRun(inputTokens: Int, outputTokens: Int, date: Date) -> String {
        "Last run: \(inputTokens.formatted()) in · \(outputTokens.formatted()) out · \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    static func usageMonth(inputTokens: Int, outputTokens: Int) -> String {
        "This month: \(inputTokens.formatted()) in · \(outputTokens.formatted()) out"
    }

    // MARK: Diagnostics

    static func analysisRunsFooter(maximumRuns: Int) -> String {
        "Stored on this device only, the last \(maximumRuns.formatted()) runs of each kind. Exports contain run outcomes, models and token counts, without episode titles, transcripts, keys, or addresses."
    }

    // MARK: Key sheet

    static let googleKeyRequirement = "Needs a Google project with billing set up. Keys on Google's free tier are too limited for these features."
    static let test = "Test"
    static let save = "Save"
    static let cancel = "Cancel"
    static let syncToggle = "Sync with iCloud Keychain"
    static let removeKey = "Remove Key"
    static let fieldPrompt = "Paste your API key"
    static let testing = "Testing…"
    static let implausibleKey = "This doesn't look like an API key. Paste the whole key."
    static let syncFooter = "A synced key is available on your devices that use iCloud Keychain. Turning sync off keeps it on this device only and removes the synced copy from your other devices."
    static let saveFailed = "The key couldn't be saved. Try again."
    static let removeFailed = "The key couldn't be removed. Try again."
    static let syncOffIncomplete = "The key is saved on this device, but the synced copy couldn't be removed from your other devices."
    static let syncedCopyAlsoElsewhere = "A synced copy is also on your other devices"
    static let removeSyncedCopy = "Remove synced copy"
    static let removeSyncedCopyTitle = "Remove the synced copy?"
    static let removeSyncedCopyMessage = "It is removed from your other devices that use iCloud Keychain. This device keeps its key."
    static let syncedCopyRemovalFailed = "The synced copy couldn't be removed. Try again."

    static func getKey(_ provider: AnalysisProvider) -> String {
        "Get a key from \(shortName(provider))"
    }

    static func removeTitle(_ provider: AnalysisProvider) -> String {
        "Remove the \(shortName(provider)) key?"
    }

    static func removeMessage(syncedCopy: AnalysisSyncedCopyStatus) -> String {
        switch syncedCopy {
        case .present:
            "The key is removed from this device, and the synced key from your other devices that use iCloud Keychain."
        case .unknown:
            "The key is removed from this device, and any synced copy from your other devices that use iCloud Keychain."
        case .absent:
            "The key is removed from this device."
        }
    }

    static let localNetworkDenied = "Allow Local Network access for opencast in Settings › Privacy & Security › Local Network."
    static let noMatchingProvider = "No provider for this model meets your routing requirements. Check the model and privacy setting."
    static let customEndpointNeedsTest = "Test and save the custom endpoint on this device in Settings › AI Services."
    static let customDisclosure = "Test sends a short request that may cost money. Ad detection and Chapters & Summary send transcript text and episode and show titles to your server. Its operator decides what it keeps."
    static let httpDisclosure = "Your key, headers and transcript travel unencrypted on this network. On another network the same address may reach a different server. HTTP settings stay on this device."

    static let testResultFreeTier = "Key works, but it is on Google's free tier, which is too limited for these features. Set up billing for its project in Google AI Studio."

    static func testResult(_ result: AnalysisKeyTestResult, provider: AnalysisProvider) -> String {
        let name = shortName(provider)
        switch result {
        case .accepted:
            return provider == .custom ? "Server and model responded" : "Key works"
        case .failed(let failure):
            switch failure {
            case .localNetworkDenied:
                return localNetworkDenied
            case .noMatchingProvider:
                return noMatchingProvider
            case .modelUnavailable where provider == .custom:
                return "Model unavailable. Check the base URL and model name."
            case .malformedAnswer where provider == .custom:
                return "The server did not return a usable answer. Check the model and thinking level."
            case .requestRejected where provider == .custom:
                return "The server rejected the request. Check the model, headers and access."
            case .invalidKey:
                return "Key not accepted"
            case .billingOrQuota:
                return "Your \(name) account needs billing or quota enabled"
            case .rateLimited, .dailyLimit, .overloaded:
                return "Key accepted, but \(name) is busy or at its limit right now"
            case .timeout, .unreachable:
                return "Couldn't reach \(name). Check your connection and try again"
            case .modelUnavailable, .requestRejected, .malformedAnswer,
                 .trialExhausted, .trialRunBound, .trialPaused, .trialUnavailable, .keyRequired:
                return "Couldn't verify the key with \(name)"
            }
        }
    }

    // MARK: Key screen

    static let keyRequiredOpenSettings = "Open Settings"
    static let keyRequiredNotNow = "Not now"

    static func keyRequiredTitle(_ status: AnalysisTrialStatus) -> String {
        switch status {
        case .exhausted: "Add a key to keep going"
        case .notStarted, .unitsLeft: "Add your own key"
        }
    }

    static func keyRequiredBody(_ status: AnalysisTrialStatus, trialDate: String, lifetimeUnits: Int) -> String {
        switch status {
        case .exhausted:
            "Your \(lifetimeUnits.formatted()) free analyses are used. Add a Google, OpenAI or custom endpoint key in Settings to run ad detection and Chapters & Summary on your own account."
        case .unitsLeft(1):
            "You have 1 free analysis left. Add a Google, OpenAI or custom endpoint key in Settings to run ad detection and Chapters & Summary on your own account."
        case .unitsLeft(let units):
            "You have \(units.formatted()) free analyses left. Add a Google, OpenAI or custom endpoint key in Settings to run ad detection and Chapters & Summary on your own account."
        case .notStarted:
            "Until \(trialDate), ad detection and Chapters & Summary work without a key. After that, every install keeps \(lifetimeUnits.formatted()) free analyses, then asks for a key."
        }
    }

    // MARK: Accessibility

    static func statusAccessibilityValue(_ presence: AnalysisKeyPresence) -> String {
        switch presence {
        case .none: noKey
        case .saved(synced: true): "Key saved, synced"
        case .saved(synced: false): "Key saved, this device only"
        }
    }

    static func providerRowHint(_ provider: AnalysisProvider) -> String {
        "Opens the \(shortName(provider)) key"
    }

    static func keyFieldLabel(_ provider: AnalysisProvider) -> String {
        "\(displayName(provider)) API key"
    }

    static func testHint(_ provider: AnalysisProvider) -> String {
        "Checks the key with \(shortName(provider)) without running an analysis"
    }

    static func getKeyHint(_ provider: AnalysisProvider) -> String {
        "Opens \(shortName(provider))'s key page in your browser"
    }

    static let removeSyncedCopyHint = "Removes the synced copy from your other devices and keeps the key on this device"

    static func strength(_ line: String) -> String {
        "Strength: \(line)"
    }

    static func weakness(_ line: String) -> String {
        "Weakness: \(line)"
    }

    static func pickerLabel(_ feature: AnalysisFeature) -> String {
        "\(featureName(feature)) model"
    }
}
