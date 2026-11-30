nonisolated enum PlaylistBuilderRouteResolution: Sendable {
    case route(PlaylistBuilderRoute)
    case keyRequired(AnalysisKeyRequiredReason)
    /// The active policy has no builder block this build accepts.
    case unavailable
}
