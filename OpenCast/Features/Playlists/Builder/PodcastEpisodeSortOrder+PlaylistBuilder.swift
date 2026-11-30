import OpenCastAnalysis

nonisolated extension PodcastEpisodeSortOrder {
    init(_ sort: PlaylistBuilderSort) {
        self = switch sort {
        case .newest: .newestFirst
        case .oldest: .oldestFirst
        case .longest: .longestFirst
        case .shortest: .shortestFirst
        }
    }
}

nonisolated extension PlaylistBuilderSort {
    init(_ sortOrder: PodcastEpisodeSortOrder) {
        self = switch sortOrder {
        case .newestFirst: .newest
        case .oldestFirst: .oldest
        case .longestFirst: .longest
        case .shortestFirst: .shortest
        }
    }
}
