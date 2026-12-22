import Observation

/// One per window: every window follows a Settings request, and each shows its own highlight.
@Observable
final class SettingsHighlightState {
    var pending: SettingsHighlight?
}
