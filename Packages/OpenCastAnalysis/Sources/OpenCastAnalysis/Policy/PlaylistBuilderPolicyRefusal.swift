/// Why this build hides a bundle's playlist builder. Logged: it names a rule, never the block's text.
public enum PlaylistBuilderPolicyRefusal: String, Error, Sendable, Hashable, CaseIterable {
    /// A member is missing or of the wrong type.
    case malformed
    /// `policy`, `revision`, `prompt`, `tools` or `limits` is empty or too long.
    case text
    case tools
    case limits
    case limitBounds = "limit_bounds"
    /// The entries break a list rule or a bound, or differ from the limits.
    case models
}
