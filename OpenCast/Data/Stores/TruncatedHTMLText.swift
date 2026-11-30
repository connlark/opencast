import Foundation
import OpenCastCore

nonisolated enum TruncatedHTMLText {
    static func collapsedText(from html: String) -> String {
        HTMLPlainText.collapsedText(from: droppingSeveredMarkup(html))
    }

    /// The cache cuts markup at a fixed length; a tag, style or script block severed there never
    /// closes, and cleaning would keep its source as text.
    private static func droppingSeveredMarkup(_ html: String) -> String {
        var html = html[...]
        for (open, close) in [("<style", "</style"), ("<script", "</script")] {
            if let block = html.range(of: open, options: [.caseInsensitive, .backwards]),
               html[block.upperBound...].range(of: close, options: .caseInsensitive) == nil {
                html = html[..<block.lowerBound]
            }
        }
        if let tag = html.lastIndex(of: "<"), !html[tag...].contains(">") {
            html = html[..<tag]
        }
        return String(html)
    }
}
