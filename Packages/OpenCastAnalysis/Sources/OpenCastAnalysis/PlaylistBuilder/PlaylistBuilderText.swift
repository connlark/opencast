/// Publisher text on its way to a provider: no link, no email address, no control or invisible
/// character. A description can carry a feed address, and a link or an address is also where
/// injected text would send a reader.
enum PlaylistBuilderText {
    static func scrubbed(_ text: String) -> String {
        var visible = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                visible.append(" ")
            case .format, .privateUse, .surrogate, .unassigned:
                break
            default:
                visible.append(scalar)
            }
        }
        return String(visible)
            .split(separator: " ", omittingEmptySubsequences: true)
            .filter { !isLinkOrAddress($0) }
            .joined(separator: " ")
    }

    /// Scrubbed, then cut at a word.
    static func cut(_ text: String, to limit: Int) -> String {
        let clean = scrubbed(text)
        guard clean.count > limit else { return clean }
        let head = clean.prefix(limit)
        let end = head.lastIndex(of: " ") ?? head.endIndex
        return String(head[..<end]) + "…"
    }

    static func isLinkOrAddress(_ token: Substring) -> Bool {
        if token.contains("://") || token.hasPrefix("//") || token.contains("@") && token.contains(".") { return true }
        // A dot before a slash is a host or an address with a path, whatever is written around it.
        if let dot = token.firstIndex(of: "."), token[dot...].contains("/") { return true }
        var core = token.drop { !$0.isLetter && !$0.isNumber }
        while let last = core.last, !last.isLetter, !last.isNumber { core.removeLast() }
        let lowered = core.lowercased()
        if lowered.hasPrefix("www.") || holdsPhoneLink(token) || holdsAddressLink(token) { return true }
        // A host, then a query, a port or a fragment.
        if let end = core.firstIndex(where: { $0 == "?" || $0 == ":" || $0 == "#" }), isHost(core[..<end]) { return true }
        // A bare host is written in lower case; `end.Next` is a missing space.
        return isHost(core) && core == lowered
    }

    /// `tel:` or `sms:` then a number, at the token's start or after a character that is not a
    /// letter, so a link inside markup goes and `Hotel:5` stays.
    private static func holdsPhoneLink(_ token: Substring) -> Bool {
        guard token.contains(":") else { return false }
        let lowered = Array(token.lowercased())
        for start in lowered.indices where start == 0 || !lowered[start - 1].isLetter {
            for scheme in [Array("tel:"), Array("sms:")] where lowered[start...].starts(with: scheme) {
                let next = start + scheme.count
                if next < lowered.count, lowered[next] == "+" || lowered[next].isASCII && lowered[next].isNumber { return true }
            }
        }
        return false
    }

    /// An IPv4 address then a fragment, a query, a port or a path. It starts where a run of digits and
    /// dots starts, after a character that is not a letter, so a version such as `v10.2.3.4:` stays.
    private static func holdsAddressLink(_ token: Substring) -> Bool {
        let characters = Array(token)
        func inRun(_ character: Character) -> Bool {
            character == "." || character.isASCII && character.isNumber
        }
        for start in characters.indices
        where (start == 0 || !characters[start - 1].isLetter && !inRun(characters[start - 1]))
            && characters[start].isASCII && characters[start].isNumber {
            // An address is at most 15 characters, so a longer run from here cannot be one; the bound
            // keeps a long run of digits linear rather than quadratic.
            var end = start
            while end < characters.count, end - start < 15, inRun(characters[end]) {
                end += 1
            }
            if end < characters.count, "#?:/".contains(characters[end]), isIPv4(Substring(String(characters[start..<end]))) {
                return true
            }
        }
        return false
    }

    private static func isIPv4(_ text: Substring) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count == 4 && labels.allSatisfy { label in
            (1...3).contains(label.count) && label.allSatisfy { $0.isASCII && $0.isNumber } && (Int(label) ?? 256) <= 255
        }
    }

    private static func isHost(_ text: Substring) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let last = labels.last, (2...24).contains(last.count),
              last.allSatisfy({ $0.isASCII && $0.isLetter })
        else {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }
}
