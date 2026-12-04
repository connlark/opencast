enum GenerateTranscriptQuestion: Equatable {
    case downloadAccurate
    case accurateStillDownloading

    var title: String {
        switch self {
        case .downloadAccurate:
            "Download the Accurate model?"
        case .accurateStillDownloading:
            "Accurate is still downloading"
        }
    }

    var message: String {
        switch self {
        case .downloadAccurate:
            "Accurate is selected, but its model isn't on this device. It is about 465 MB. Keep opencast open while it downloads, then generate the transcript again."
        case .accurateStillDownloading:
            "Generate the transcript again when it finishes. Settings › Transcription shows its progress."
        }
    }

    var offersDownload: Bool {
        self == .downloadAccurate
    }
}
