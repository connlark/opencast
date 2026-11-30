import Foundation
import OpenCastAnalysis

nonisolated extension PlaylistBuilderAppLibrary {
    func search(_ text: String, _ query: Query) async -> Page? {
        let shows = query.shows.map { Set($0.map(\.podcastID)).intersection(followedPodcastIDs) } ?? followedPodcastIDs
        let hits: [EpisodeSearchIndexHit]
        do {
            hits = try await cache.searchEpisodes(
                EpisodeSearchIndexRequest(
                    query: text,
                    mode: .fullText,
                    activePodcastIDs: shows,
                    includesTranscripts: false,
                    snippetHitLimit: 0,
                    limit: EpisodeSearchIndexRequest.maximumLimit
                )
            )
        } catch {
            return nil
        }
        let matches = matcher(query)
        let found = hits.compactMap { hit -> (episode: EpisodeListItemSnapshot, matchedInText: Bool)? in
            guard let index = episodeIndexByID[hit.episodeID], matches(snapshot.episodes[index]) else {
                return nil
            }
            let fields = hit.scoreTrace.matchedFields
            return (snapshot.episodes[index], !fields.contains(.title) && !fields.contains(.podcastTitle))
        }
        let page = Array(paged(found, query))
        let excerpts = await matchExcerpts(
            of: text,
            for: Set(page.filter { $0.matchedInText }.map { $0.episode.episodeID }),
            in: shows
        )
        let starts = await aboutTexts(
            for: page.map { $0.episode }.filter { excerpts[$0.episodeID] == nil },
            maximumCharacters: Self.shortTextSourceCharacters
        )
        return Page(
            rows: page.map { hit in
                row(hit.episode, about: excerpts[hit.episode.episodeID] ?? starts[hit.episode.episodeID])
            },
            total: found.count
        )
    }

    /// The index quotes the match from its own copy of the whole summary and notes; the first
    /// search asks for no snippets because its hits are filtered before the page is known.
    private func matchExcerpts(of text: String, for episodeIDs: Set<String>, in shows: Set<String>) async -> [String: String] {
        guard !episodeIDs.isEmpty,
              let hits = try? await cache.searchEpisodes(
                  EpisodeSearchIndexRequest(
                      query: text,
                      mode: .fullText,
                      activePodcastIDs: shows,
                      allowedEpisodeIDs: episodeIDs,
                      includesTranscripts: false,
                      snippetHitLimit: episodeIDs.count,
                      limit: EpisodeSearchIndexRequest.maximumLimit
                  )
              )
        else {
            return [:]
        }
        var excerpts: [String: String] = [:]
        for hit in hits {
            if let snippet = hit.snippet, !snippet.isEmpty {
                excerpts[hit.episodeID] = snippet
            }
        }
        return excerpts
    }
}
