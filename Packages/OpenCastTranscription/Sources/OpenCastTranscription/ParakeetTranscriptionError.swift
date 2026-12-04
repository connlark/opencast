import Foundation

public enum ParakeetTranscriptionError: Error, LocalizedError, Equatable, Sendable {
    case modelMismatch(String)

    public var errorDescription: String? {
        switch self {
        case let .modelMismatch(reason):
            "The installed Parakeet model does not match its description: \(reason)."
        }
    }
}
