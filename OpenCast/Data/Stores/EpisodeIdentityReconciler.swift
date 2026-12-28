import Foundation
import OpenCastCore

nonisolated enum EpisodeIdentityReconciler {
    struct Candidate: Equatable, Sendable {
        let episodeID: String
        let guid: String?
        let audioURL: String?
        let title: String
        let publishedAt: Date?

        init(
            episodeID: String,
            guid: String?,
            audioURL: String?,
            title: String,
            publishedAt: Date?
        ) {
            self.episodeID = episodeID
            self.guid = guid
            self.audioURL = audioURL
            self.title = title
            self.publishedAt = publishedAt
        }

        init(episode: Episode) {
            self.init(
                episodeID: episode.id.rawValue,
                guid: episode.guid,
                audioURL: episode.audioURL?.absoluteString,
                title: episode.title,
                publishedAt: episode.publishedAt
            )
        }

        init(listItem: EpisodeListItemSnapshot) {
            self.init(
                episodeID: listItem.episodeID,
                guid: listItem.guid,
                audioURL: listItem.audioURL,
                title: listItem.title,
                publishedAt: listItem.publishedAt
            )
        }

        var normalizedGUID: String? {
            guid?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }

        var publicationSecond: Int? {
            publishedAt.map { Int($0.timeIntervalSince1970) }
        }
    }

    private enum Tier: CaseIterable {
        case guid
        case audioURL
        case titleAndDate
        case title

        func key(for candidate: Candidate) -> String? {
            switch self {
            case .guid:
                candidate.normalizedGUID
            case .audioURL:
                candidate.audioURL.map(URLCanonicalizer.canonicalString(forRawString:))
            case .titleAndDate:
                candidate.publicationSecond.map { "\(EpisodeIdentity.normalizedTitle(candidate.title))|\($0)" }
            case .title:
                EpisodeIdentity.normalizedTitle(candidate.title).nilIfEmpty
            }
        }

        func allows(_ departed: Candidate, _ successor: Candidate) -> Bool {
            switch self {
            case .guid, .titleAndDate:
                return true
            case .audioURL:
                guard let oldGUID = departed.normalizedGUID, let newGUID = successor.normalizedGUID,
                      let oldDate = departed.publicationSecond, let newDate = successor.publicationSecond else {
                    return true
                }
                return oldGUID == newGUID || oldDate == newDate
            case .title:
                return departed.normalizedGUID == nil && departed.audioURL == nil
            }
        }
    }

    struct Match: Equatable, Sendable {
        let departedEpisodeID: String
        let successorEpisodeID: String
    }

    @concurrent
    static func matchesConcurrently(departed: [Candidate], successors: [Candidate]) async -> [Match] {
        matches(departed: departed, successors: successors)
    }

    static func matches(departed: [Candidate], successors: [Candidate]) -> [Match] {
        var departedPool = departed
        var successorPool = successors
        var matches: [Match] = []

        for tier in Tier.allCases {
            matchTier(
                departed: &departedPool,
                successors: &successorPool,
                matches: &matches,
                tier: tier
            )
        }

        return matches
    }

    private static func matchTier(
        departed: inout [Candidate],
        successors: inout [Candidate],
        matches: inout [Match],
        tier: Tier
    ) {
        guard !departed.isEmpty, !successors.isEmpty else {
            return
        }

        let departedByKey = candidateCountsByKey(departed, key: tier.key)
        let successorsByKey = candidateCountsByKey(successors, key: tier.key)

        var matchedDepartedIDs = Set<String>()
        var matchedSuccessorIDs = Set<String>()
        for (tierKey, departedGroup) in departedByKey where departedGroup.count == 1 {
            guard let successorGroup = successorsByKey[tierKey], successorGroup.count == 1,
                  tier.allows(departedGroup[0], successorGroup[0]) else {
                continue
            }
            matches.append(
                Match(
                    departedEpisodeID: departedGroup[0].episodeID,
                    successorEpisodeID: successorGroup[0].episodeID
                )
            )
            matchedDepartedIDs.insert(departedGroup[0].episodeID)
            matchedSuccessorIDs.insert(successorGroup[0].episodeID)
        }

        departed.removeAll { matchedDepartedIDs.contains($0.episodeID) }
        successors.removeAll { matchedSuccessorIDs.contains($0.episodeID) }
    }

    private static func candidateCountsByKey(
        _ candidates: [Candidate],
        key: (Candidate) -> String?
    ) -> [String: [Candidate]] {
        var groups: [String: [Candidate]] = [:]
        for candidate in candidates {
            guard let candidateKey = key(candidate) else {
                continue
            }
            groups[candidateKey, default: []].append(candidate)
        }
        return groups
    }
}

nonisolated private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
