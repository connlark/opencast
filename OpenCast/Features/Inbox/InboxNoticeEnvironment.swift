import SwiftUI

extension EnvironmentValues {
    /// No other tab, pushed screen or root sheet covers this window's Inbox root.
    @Entry var isInboxRootFrontmost = false
    @Entry var isLaunchRefreshFinished = false
}
