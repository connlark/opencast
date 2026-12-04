import OpenCastTranscription

enum TranscriptionModelState: Equatable, Sendable {
    case unknown
    case notInstalled
    case checking
    case installing(OpenCastWhisperModelInstallProgress)
    case installed(OpenCastWhisperModelInstalledSummary)
    case repairAvailable(OpenCastWhisperModelInstalledSummary)
    case deleting
    case failed(String)

    var installedSummary: OpenCastWhisperModelInstalledSummary? {
        switch self {
        case .installed(let summary), .repairAvailable(let summary):
            summary
        case .unknown, .notInstalled, .checking, .installing, .deleting, .failed:
            nil
        }
    }
}
