import Foundation

nonisolated struct LocalLibraryCacheLoadError: LocalizedError {
    let underlying: any Error
    var recovery: LocalLibraryCacheRecovery?

    var canRebuild: Bool { recovery != nil }

    var errorDescription: String? {
        if canRebuild {
            "The episode list on this device is damaged. opencast will try to rebuild it from your shows. Older episodes may be missing. Your original files, downloads and listening progress will stay on this device."
        } else {
            "opencast couldn’t read the episode list on this device. Try again. If the problem continues, contact support."
        }
    }
}
