public enum PlaylistBuilderRanCall<ShowRef: Hashable & Sendable>: Sendable, Hashable {
    /// `search` is the model's text after the scrubber; the library searched it as the model wrote it.
    case episodes(PlaylistBuilderEpisodeQuery<ShowRef>, search: String?)
    case page(offset: Int)
}
