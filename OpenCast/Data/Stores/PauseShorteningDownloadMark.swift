import Foundation

nonisolated struct PauseShorteningDownloadMark: Equatable, RawRepresentable {
    enum State: String {
        case made
        case cancelled
    }

    let state: State
    let podcastID: String

    init(state: State, podcastID: String) {
        self.state = state
        self.podcastID = podcastID
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let state = State(rawValue: String(parts[0])) else {
            return nil
        }
        self.init(state: state, podcastID: String(parts[1]))
    }

    var rawValue: String {
        "\(state.rawValue) \(podcastID)"
    }
}
