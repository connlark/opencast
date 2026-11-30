import Foundation

nonisolated extension PlaylistBuilderAppLibrary {
    // Ten raw characters for each one a tool shows, so markup rarely starves what is shown: 200
    // for a list, search or show row, 700 for `get_episodes`.
    static let shortTextSourceCharacters = 2_000
    static let longTextSourceCharacters = 7_000
    /// The shortest string that can hold a 96-bit token in base64.
    static let ownIdentifierMinimumLength = 16

    func aboutTexts(for episodes: [EpisodeListItemSnapshot], maximumCharacters: Int) async -> [String: String] {
        guard !episodes.isEmpty,
              let htmlByEpisodeID = try? await cache.episodeTexts(
                  episodeIDs: episodes.map(\.episodeID),
                  maximumCharacters: maximumCharacters
              )
        else {
            return [:]
        }
        var abouts: [String: String] = [:]
        for episode in episodes {
            guard let html = htmlByEpisodeID[episode.episodeID] else {
                continue
            }
            let about = TruncatedHTMLText.collapsedText(from: html)
            if !about.isEmpty {
                abouts[episode.episodeID] = about
            }
        }
        return abouts
    }

    static func about(fromHTML html: String) -> String {
        TruncatedHTMLText.collapsedText(from: String(html.prefix(shortTextSourceCharacters)))
    }

    static func droppingOwnIdentifiers(of episode: EpisodeListItemSnapshot, from text: String) -> String {
        droppingTokens(equalTo: [episode.guid, episode.episodeID, episode.podcastID], from: text)
    }

    static func droppingOwnIdentifiers(of show: PlaylistBuilderLibrarySnapshot.Show, from text: String) -> String {
        droppingTokens(equalTo: [show.podcastID], from: text)
    }

    /// A playlist has no GUID or feed address of its own: its id, and the feed addresses its rule
    /// stands for, are what the model never sees.
    static func droppingOwnIdentifiers(of playlist: PlaylistSummary, from text: String) -> String {
        let ruleFeeds = (playlist.rule?.podcastIDs ?? []) + (playlist.rule?.priorityPodcastIDs ?? [])
        return droppingTokens(equalTo: [playlist.playlistID] + ruleFeeds, from: text)
    }

    /// Text with no such token comes back as it was, spacing included.
    private static func droppingTokens(equalTo identifiers: [String?], from text: String) -> String {
        let own = Set(
            identifiers
                .compactMap { $0 }
                .filter { $0.count >= ownIdentifierMinimumLength }
                .map { comparable($0[...]) }
        )
        guard !own.isEmpty else {
            return text
        }
        let tokens = visible(text).split(separator: " ")
        let kept = tokens.filter { !own.contains(comparable($0)) }
        return kept.count == tokens.count ? text : kept.joined(separator: " ")
    }

    /// The text as the engine's cleanup will leave it: an invisible character inside a copy of an
    /// identifier must not hide that copy here and then vanish on the way out.
    private static func visible(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                scalars.append(" ")
            case .format, .privateUse, .surrogate, .unassigned:
                break
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// Case and edge punctuation do not count, so `(GUID).` still matches its row's GUID.
    private static func comparable(_ token: Substring) -> String {
        var core = token
        while let first = core.first, !first.isLetter, !first.isNumber {
            core.removeFirst()
        }
        while let last = core.last, !last.isLetter, !last.isNumber {
            core.removeLast()
        }
        return core.lowercased()
    }
}
