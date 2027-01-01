import Foundation

enum OpenCastConstants {
    static let thisAmericanLifeFeedURL = "https://www.thisamericanlife.org/podcast/rss.xml"
    static let restIsScienceFeedURL = "https://feeds.megaphone.fm/GLT6907573392"

    static var addByFeedURLInitialText: String {
        let environment = ProcessInfo.processInfo.environment
        if environment["OPENCAST_UI_TESTING"] == "1",
           let override = environment["OPENCAST_DEFAULT_FEED_URL"] {
            return override
        }

        return ""
    }

    static let supportURL = URL(string: "https://support.opencast.mobile/support")!
    static let privacyPolicyURL = URL(string: "https://support.opencast.mobile/privacy")!
    static let sourceCodeURL = URL(string: "https://github.com/connlark/opencast")!
    static let changelogURL = URL(string: "https://github.com/connlark/opencast/releases")!
    static let modelDiscussionURL = URL(string: "https://github.com/connlark/opencast/discussions/48")!
    static let websiteURL = URL(string: "https://opencast.mobile/")!
    static let appStoreID = "6766770733"
    static let appStoreURL = URL(string: "https://apps.apple.com/app/opencast/id\(appStoreID)")!
    static let appStoreWriteReviewURL = URL(
        string: "https://apps.apple.com/app/opencast/id\(appStoreID)?action=write-review"
    )!
    /// Always the production origin: the token works on any ShareWorker host.
    static let episodeShareBaseURL = URL(string: "https://opencast.mobile/e/")!
    static let applePodcastsOPMLShortcutURL = URL(
        string: "https://www.icloud.com/shortcuts/f1cc341b82494ad09166fd9133d16cf3"
    )!
}
