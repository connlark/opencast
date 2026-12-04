import OpenCastTranscription

nonisolated enum DownloadableTranscriptionModel: CaseIterable, Hashable, Sendable {
    case whisperTiny
    case parakeet

    var modelIdentifier: String {
        switch self {
        case .whisperTiny:
            OpenCastWhisperModel.tinyEnglish.rawValue
        case .parakeet:
            OpenCastParakeetModel.v2.modelIdentifier
        }
    }

    var version: String {
        switch self {
        case .whisperTiny:
            OpenCastWhisperModel.tinyEnglish.defaultRemoteVersion
        case .parakeet:
            OpenCastParakeetModel.v2.version
        }
    }
}
