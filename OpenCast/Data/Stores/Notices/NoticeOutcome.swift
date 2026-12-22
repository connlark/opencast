import Foundation

struct NoticeOutcome: Codable, Equatable, Identifiable {
    /// The rule's id.
    let id: String
    let kind: NoticeKind
    let symbol: String
    let title: String
    let summary: String
    let body: String
    let primaryTitle: String
    var showings: Int
    /// Nil when the notice was ended before it was ever on screen.
    var lastShownAt: Date?
    var ending: NoticeEnding?
    var endedAt: Date?
}

extension NoticeOutcome {
    init(notice: Notice, showings: Int, lastShownAt: Date?) {
        self.init(
            id: notice.id,
            kind: notice.kind,
            symbol: notice.symbol,
            title: notice.title,
            summary: notice.summary,
            body: notice.body,
            primaryTitle: notice.primaryTitle,
            showings: showings,
            lastShownAt: lastShownAt
        )
    }
}
