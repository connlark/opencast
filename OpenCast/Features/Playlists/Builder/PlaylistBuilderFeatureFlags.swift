import Foundation

enum PlaylistBuilderFeatureFlags {
    nonisolated static let isEnabled = true

    #if DEBUG
    nonisolated static let enableArgument = "--playlist-builder-enabled"
    nonisolated static let enableEnvironmentKey = "OPENCAST_PLAYLIST_BUILDER_ENABLED"
    #endif

    nonisolated static var isEnabledForProcess: Bool {
        #if DEBUG
        if PlaylistBuilderEvaluationRunner.isRequested
            || isRequested(argument: enableArgument, environmentKey: enableEnvironmentKey) {
            return true
        }
        #endif
        return isEnabled
    }

    #if DEBUG
    private nonisolated static func isRequested(argument: String, environmentKey: String) -> Bool {
        let processInfo = ProcessInfo.processInfo
        return processInfo.arguments.contains(argument) || processInfo.environment[environmentKey] == "1"
    }
    #endif
}
