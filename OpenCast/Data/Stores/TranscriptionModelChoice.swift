import Foundation

enum TranscriptionModelChoice: String, CaseIterable, Hashable, Identifiable, Sendable {
    // Raw values are persisted in LocalPreferenceRecord; do not rename.
    case fastTinyEnglish = "fastTinyEnglish"
    case accurateParakeet = "accurateParakeet"

    static let defaultChoice: TranscriptionModelChoice = .fastTinyEnglish

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .fastTinyEnglish:
            "Fast"
        case .accurateParakeet:
            "Accurate"
        }
    }

    var detail: String {
        switch self {
        case .fastTinyEnglish:
            "Downloaded tiny English model; fastest, lower accuracy."
        case .accurateParakeet:
            "Downloaded Parakeet model; more accurate, for shows in English."
        }
    }

    var model: DownloadableTranscriptionModel {
        switch self {
        case .fastTinyEnglish:
            .whisperTiny
        case .accurateParakeet:
            .parakeet
        }
    }
}
