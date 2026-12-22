import SwiftUI

enum NoticeKind: String, Codable {
    // Raw values are persisted in LocalPreferenceRecord; do not rename.
    case tip
    case headsUp
    case problem

    var label: String {
        switch self {
        case .tip: "Tip"
        case .headsUp: "Heads-up"
        case .problem: "Problem"
        }
    }

    var tint: Color {
        switch self {
        case .tip: .blue
        case .headsUp: .orange
        case .problem: .red
        }
    }

    var lifetime: Duration? {
        switch self {
        case .tip, .headsUp: .seconds(12)
        case .problem: nil
        }
    }
}
