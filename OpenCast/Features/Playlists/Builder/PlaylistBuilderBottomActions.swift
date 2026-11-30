struct PlaylistBuilderBottomActions {
    let allow: () -> Void
    let notNow: () -> Void
    let stop: () -> Void
    let openSettings: () -> Void
    let tryAgainOnNewSession: () -> Void
    let newRequest: () -> Void
    let tryAgain: () -> Void
    let send: () -> Void
}
