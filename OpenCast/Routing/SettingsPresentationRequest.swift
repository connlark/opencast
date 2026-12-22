struct SettingsPresentationRequest: Equatable {
    /// Makes asking for the same screen again a change.
    let sequence: Int
    let route: SettingsRoute
    let highlight: SettingsHighlight?
}
