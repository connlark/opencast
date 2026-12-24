enum PodcastPauseShorteningOverride {
    static func resolved(in record: SubscriptionRecord) -> Bool? {
        guard PodcastPlaybackRateOverride.resolved(record.playbackRate) != nil else {
            return nil
        }

        switch record.pauseShortening {
        case 1:
            return false
        case 2:
            return true
        default:
            return nil
        }
    }

    static func stored(_ isEnabled: Bool?) -> Int {
        switch isEnabled {
        case nil:
            0
        case false?:
            1
        case true?:
            2
        }
    }

    static func merged(_ records: some Sequence<SubscriptionRecord>) -> Int {
        records.map { stored(resolved(in: $0)) }.max() ?? 0
    }
}
