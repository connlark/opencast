import Foundation
import OpenCastAnalysis

nonisolated enum PlaylistBuilderCopy {
    static let menuSectionTitle = "With AI · Beta"
    static let menuItemTitle = "Build a Playlist…"
    static let organizerMenuItemSubtitle = "Apple Intelligence, from one show"
    static let sheetTitle = "Build a Playlist"
    static let build = "Build"
    static let allow = "Allow"
    static let notNow = "Not Now"
    static let stop = "Stop"
    static let tryAgain = "Try Again"
    static let openSettings = "Open Settings"
    static let newRequest = "New Request"
    static let savePlaylist = "Save Playlist"
    static let saveSmartPlaylist = "Save Smart Playlist"
    static let discard = "Discard"
    static let keepEditing = "Keep Editing"
    static let cancel = "Cancel"
    static let send = "Send"
    static let rename = "Rename"
    static let edit = "Edit"
    static let done = "Done"

    static let requestPrompt = "What should it play?"
    static let examplesHeader = "Examples"
    static let exampleNewsShows = "My news shows, newest first"
    static let exampleCatchUp = "Catch me up on this week in under two hours"
    static let exampleOneTopic = "Everything about one topic across my shows"
    static let exampleUnfinished = "Long episodes I started and never finished"
    static let learnMore = "Learn More"
    static let checkingGoogleKey = "Checking your Google key…"
    static let freeTierKeyCause = "This key is on Google’s free tier. It is too limited to build a playlist, and Google may use what a free-tier key sends to improve its products."
    static let freeTierKeyNextStep = "Set up billing for the key’s project in Google AI Studio, then try again."
    static let freeTierKey = "\(freeTierKeyCause) \(freeTierKeyNextStep)"
    static let billingUnconfirmed = "opencast could not confirm this key has billing set up, so your request was not sent. Try again in a moment."
    static let keyRemovedNextStep = "Add one in Settings › AI Services."

    static let consentSentItems = [
        "Titles",
        "Authors",
        "Languages",
        "Descriptions",
        "Dates",
        "Lengths",
        "Episode counts",
        "Which episodes you have played or started",
        "Your playlists’ names and rules",
    ]
    static let consentNeverSent = "Audio, transcripts, your private notes, and the feed addresses and links in your library are never sent."
    static let consentTurnOff = "You can turn this off in Settings › AI Services."

    static let readingShows = "Reading your shows…"
    static let listingEpisodes = "Listing episodes…"
    static let searching = "Searching…"
    static let lookingCloser = "Looking closer…"
    static let checkingPlaylists = "Checking your playlists…"
    static let drafting = "Drafting…"
    static let stopped = "Stopped"
    static let unplayed = "unplayed"
    static let inProgress = "in progress"
    static let played = "played"
    static let fromToday = "from today"
    static let sinceYesterday = "since yesterday"

    static let followUpPrompt = "Change something…"
    static let lostUnfollowedShows = "Some of these shows are no longer in your library and were taken out. Check the playlist, then save again."
    static let showsHeader = "Shows"
    static let matchingNowHeader = "Matching Now"
    static let noShowsChosen = "Choose at least one show, or switch this playlist to all shows."
    static let allShows = "All Shows"
    static let newEpisodesJoin = "New episodes join as they arrive."
    static let keepsItselfUpToDate = "It keeps itself up to date."
    static let ruleEpisodes = "Episodes"
    static let ruleUnplayedEpisodes = "Unplayed episodes"
    static let ruleEpisodesInProgress = "Episodes in progress"
    static let rulePlayedEpisodes = "Played episodes"
    static let ruleFromAllYourShows = "from all your shows"
    static let ruleFromTheLastYear = "from the last year"
    static let ruleNewest = "newest"
    static let ruleOldest = "oldest"
    static let ruleLongest = "longest"
    static let ruleShortest = "shortest"

    static let couldNotBuildTitle = "Couldn’t Build a Playlist"
    static let couldNotChangeTitle = "Couldn’t Change the Playlist"
    static let nothingFoundTitle = "Nothing Found"
    static let nothingChangedTitle = "Nothing Changed"
    static let nothingFoundStandIn = "Nothing in your library fits that."
    static let nothingFoundHint = "Try naming a show, a topic or a time span."
    static let limitWithDraft = "This took more steps than one request allows. Here is what it had."
    static let limitWithoutDraftCause = "This took more steps than one request allows."
    static let limitWithoutDraftNextStep = "Try a narrower request."

    static func durationIssue(_ issue: PlaylistBuilderDurationIssue) -> String {
        switch issue {
        case .unverified: "opencast couldn’t verify the earlier playlist against your new time limit."
        case .tooLong: "The selected episodes ran too long for your time limit."
        case .unknownLength: "Some episodes had no length, so opencast couldn’t verify the total time."
        case .smartRule: "A smart playlist changes as episodes arrive, so it can’t guarantee a total time."
        }
    }

    static let noConnectionNextStep = "Check your connection, then try again."
    static let timeoutNextStep = "Try again."
    static let rateLimitNextStep = "Wait a moment, then try again."
    static let overloadedNextStep = "Wait a moment, then try again."
    static let dailyLimitCause = "Your Google key has used its daily limit, which resets at midnight Pacific time."
    static let dailyLimitNextStep = "Try again after it resets."
    static let keyNotAcceptedNextStep = "Check it in Settings › AI Services."
    static let modelUnavailableNextStep = "You can add a key for another provider in Settings › AI Services."
    static let requestNotAcceptedNextStep = "Try wording it differently."
    static let unusableAnswerNextStep = "Try again, or word the request differently."
    static let answerCutOffNextStep = "Try a narrower request."
    static let declinedNextStep = "Try wording it differently."
    static let keyChangedNextStep = "Start a new request."
    static let keyUnreadableCause = "Your saved key couldn’t be read."
    static let keyUnreadableNextStep = "Unlock your device and try again."
    static let keyUnreadableLine = "\(keyUnreadableCause) \(keyUnreadableNextStep)"
    static let cannotContinueWithDraftCause = "This conversation can’t take another change."
    static let cannotContinueWithDraftNextStep = "Save, or start a new request."
    static let cannotContinueWithDraftLine = "\(cannotContinueWithDraftCause) \(cannotContinueWithDraftNextStep)"
    static let cannotContinueWithoutDraftCause = "This conversation can’t be continued."
    static let cannotContinueWithoutDraftNextStep = "Start a new request."
    static let cannotContinueWithoutDraftLine = "\(cannotContinueWithoutDraftCause) \(cannotContinueWithoutDraftNextStep)"
    static let sessionFullWithDraftCause = "This conversation is full."
    static let sessionFullWithDraftNextStep = "Save, or start a new request."
    static let sessionFullWithDraftLine = "\(sessionFullWithDraftCause) \(sessionFullWithDraftNextStep)"
    static let sessionFullWithoutDraftCause = "This conversation is full."
    static let sessionFullWithoutDraftNextStep = "Start a new request."
    static let sessionFullWithoutDraftLine = "\(sessionFullWithoutDraftCause) \(sessionFullWithoutDraftNextStep)"
    static let followUpWithoutWordsCause = "The playlist is as it was."

    static let stepDoneValue = "Done"
    static let stepInProgressValue = "In progress"

    static func menuItemSubtitle(_ provider: AnalysisProvider) -> String {
        "Your \(provider.shortName) key, from all your shows"
    }

    static func subtitle(_ provider: AnalysisProvider) -> String {
        "\(provider.shortName) · Beta"
    }

    static func discardTitle(draftCount: Int) -> String {
        draftCount == 1 ? "Discard this playlist?" : "Discard these playlists?"
    }

    static func requestDisclosure(_ provider: AnalysisProvider) -> String {
        "Your request and details of your shows and episodes go to \(provider.shortName) with your key."
    }

    static func keyRemovedCause(_ provider: AnalysisProvider) -> String {
        "The \(provider.shortName) key was removed."
    }

    static func keyRemovedLine(_ provider: AnalysisProvider) -> String {
        "\(keyRemovedCause(provider)) \(keyRemovedNextStep)"
    }

    static func consentTitle(_ provider: AnalysisProvider) -> String {
        "Send library details to \(provider.shortName)?"
    }

    static func consentWhatIsSent(_ provider: AnalysisProvider) -> String {
        "To build a playlist, opencast sends \(provider.shortName) your request, today’s date, and details of your shows and episodes:"
    }

    static func consentWhereItGoes(_ provider: AnalysisProvider) -> String {
        let name = provider.shortName
        return "It goes straight from this device to \(name) with your key, under \(name)’s terms and your account’s settings there. opencast receives none of it."
    }

    static func waiting(for model: String) -> String {
        "Waiting for \(model)…"
    }

    static func readShows(_ count: Int) -> String {
        count == 0 ? "Found no shows" : inflected("Read your ^[\(count) show](inflect: true)")
    }

    static func readMoreShows(_ count: Int) -> String {
        inflected("Read ^[\(count) more show](inflect: true)")
    }

    static func listedEpisodes(_ count: Int) -> String {
        count == 0 ? "Listed no episodes" : inflected("Listed ^[\(count) episode](inflect: true)")
    }

    static func listedMoreEpisodes(_ count: Int) -> String {
        inflected("Listed ^[\(count) more episode](inflect: true)")
    }

    static func foundEpisodes(_ count: Int) -> String {
        count == 0 ? "Found no episodes" : inflected("Found ^[\(count) episode](inflect: true)")
    }

    static func foundEpisodes(_ count: Int, for query: String) -> String {
        "\(foundEpisodes(count)) for “\(query)”"
    }

    static func lookedCloser(_ count: Int) -> String {
        count == 0 ? "Looked closer at no episodes" : inflected("Looked closer at ^[\(count) episode](inflect: true)")
    }

    static func checkedPlaylists(_ count: Int) -> String {
        count == 0 ? "Found no playlists" : inflected("Checked your ^[\(count) playlist](inflect: true)")
    }

    static func checkedMorePlaylists(_ count: Int) -> String {
        inflected("Checked ^[\(count) more playlist](inflect: true)")
    }

    static func drafted(_ name: String) -> String {
        "Drafted “\(name)”"
    }

    static func builtInSteps(_ count: Int) -> String {
        inflected("Built in ^[\(count) step](inflect: true)")
    }

    static func stepRow(_ words: String, filters: [String]) -> String {
        filters.isEmpty ? words : "\(words): \(filters.joined(separator: ", "))"
    }

    static func inShows(_ count: Int) -> String {
        inflected("in ^[\(count) show](inflect: true)")
    }

    static func inShow(_ title: String) -> String {
        "in \(title)"
    }

    static func lengthUnder(_ minutes: Int) -> String {
        "under \(length(minutes))"
    }

    static func lengthOrMore(_ minutes: Int) -> String {
        "\(length(minutes)) or more"
    }

    static func lengthBetween(_ minimum: Int, _ maximum: Int) -> String {
        minimum < 60 && maximum < 60
            ? "\(minimum) to \(maximum) min"
            : "\(length(minimum)) to \(length(maximum))"
    }

    static func fromTheLastDays(_ days: Int) -> String {
        days == 1 ? "from the last day" : inflected("from the last ^[\(days) day](inflect: true)")
    }

    static func sinceDate(_ date: String) -> String {
        "since \(date)"
    }

    static func beforeDate(_ date: String) -> String {
        "before \(date)"
    }

    static func dateRange(from start: String, to end: String) -> String {
        "\(start) to \(end)"
    }

    static func builtWith(_ model: String) -> String {
        "Built with \(model) on your key."
    }

    static func draftEpisodeDetail(show: String, length: String?) -> String {
        length.map { "\(show) · \($0)" } ?? show
    }

    static func lostListenerEdits(_ model: String) -> String {
        "\(model) rewrote this playlist, so your edits were replaced."
    }

    static func smartPlaylistSummary(_ matchCount: Int) -> String {
        "Smart Playlist · \(episodeCount(matchCount))"
    }

    static func episodeCount(_ count: Int) -> String {
        count == 0 ? "No episodes" : inflected("^[\(count) episode](inflect: true)")
    }

    static func unplayedCount(_ count: Int) -> String {
        "\(count.formatted()) unplayed"
    }

    static func ruleFromTheseShows(_ count: Int) -> String {
        inflected("from these ^[\(count) show](inflect: true)")
    }

    static func ruleFromShow(_ title: String) -> String {
        "from \(title)"
    }

    static func ruleSentence(episodes: String, details: [String], sort: String) -> String {
        "\(([episodes] + details).joined(separator: " ")), \(sort) first."
    }

    static func limitedRuleSentence(limit: Int, sort: String, episodes: String, details: [String]) -> String {
        "\((["The \(limit.formatted()) \(sort) \(episodes.lowercased())"] + details).joined(separator: " "))."
    }

    static func ruleShowComesFirst(_ title: String) -> String {
        "\(title) comes first."
    }

    static func ruleShowsComeFirst(_ count: Int) -> String {
        inflected("^[\(count) show](inflect: true) come first.")
    }

    static func noConnectionCause(_ provider: AnalysisProvider) -> String {
        "Couldn’t reach \(provider.shortName)."
    }

    static func timeoutCause(_ provider: AnalysisProvider) -> String {
        "\(provider.shortName) took too long to answer."
    }

    static func rateLimitCause(_ provider: AnalysisProvider) -> String {
        "\(provider.shortName) is busy or at its limit."
    }

    static func overloadedCause(_ provider: AnalysisProvider) -> String {
        "\(provider.shortName) is overloaded right now."
    }

    static func billingOrQuotaCause(_ provider: AnalysisProvider) -> String {
        "Your \(provider.shortName) account needs billing or quota enabled."
    }

    static func billingOrQuotaNextStep(_ provider: AnalysisProvider) -> String {
        "Set it up with \(provider.shortName), then try again."
    }

    static func keyNotAcceptedCause(_ provider: AnalysisProvider) -> String {
        "\(provider.shortName) didn’t accept the key."
    }

    static func modelUnavailableCause(_ model: String) -> String {
        "\(model) isn’t available on this key."
    }

    static func requestNotAcceptedCause(_ provider: AnalysisProvider) -> String {
        "\(provider.shortName) didn’t accept the request."
    }

    static func unusableAnswerCause(_ model: String) -> String {
        "\(model) gave an answer opencast couldn’t use."
    }

    static func answerCutOffCause(_ model: String) -> String {
        "\(model)’s answer was cut off."
    }

    static func declinedCause(_ model: String) -> String {
        "\(model) declined this request."
    }

    static func keyChangedCause(_ provider: AnalysisProvider) -> String {
        "The \(provider.shortName) key changed or was removed."
    }

    static func waitingAccessibilityLabel(for model: String) -> String {
        "Waiting for \(model)"
    }

    static func draftReadyAnnouncement(_ name: String) -> String {
        "Draft ready: \(name)"
    }

    private static func inflected(_ value: String.LocalizationValue) -> String {
        String(AttributedString(localized: value).characters)
    }

    private static func length(_ minutes: Int) -> String {
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours == 0 {
            return "\(minutes) min"
        }
        if remainder == 0 {
            return "\(hours) hr"
        }
        return "\(hours) hr \(remainder) min"
    }
}
