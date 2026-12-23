struct Notice: Identifiable {
    /// The rule's id.
    let id: String
    let symbol: String
    let title: String
    let summary: String
    let body: String
    let primaryTitle: String
    let route: SettingsRoute
}
