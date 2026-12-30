struct PlaylistBuilderTimeLimit: Sendable, Hashable {
    enum Request: Sendable, Equatable {
        case inherit
        case flexible
        case bounded(PlaylistBuilderTimeLimit)
    }

    let seconds: Double
    let inclusive: Bool

    func allows(_ total: Double) -> Bool {
        inclusive ? total <= seconds : total < seconds
    }

    var requirement: String {
        "\(inclusive ? "at most" : "less than") \(seconds) seconds"
    }

    static func parse(_ request: String, pending: Self?) -> Request {
        let text = request.lowercased()
            .replacing(#/[\s‑-]+/#, with: " ")
            .replacing("half an hour", with: "30 minutes")
            .replacing(#/(\d)(?=[hms])/#) { "\($0.1) " }
        let duration = #/\b(\d+(?:\.\d+)?|(?:(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety) )?[a-z]+)( and a half)? (hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)(?![a-z])/#
        let strict = #/(?:\b(?:under|less than|shorter than|below)|<) ?$/#
        let inclusive = #/(?:\b(?:at most|not? (?:more|longer) than|up to|within|not over|max(?:imum)?(?: of)?|limit of)|<=|≤) ?$/#
        let capped = #/\b(?:(?:limit(?:ed)?|cap(?:ped)?)(?: it)? (?:to|at)|(?:do not|don['’]t|not to) exceed) ?$/#
        let maximum = #/ ?(?:max(?:imum)?|or less|or shorter|at most|or under|limit|cap)\b/#
        var timing = Request.inherit
        for match in text.matches(of: duration) {
            guard let quantity = number(match.1), quantity.isFinite else { continue }
            let before = text[..<match.range.lowerBound]
            var after = text[match.range.upperBound...]
            let unit = match.3.first
            let scale: Double = unit == "h" ? 3_600 : unit == "m" ? 60 : 1
            var seconds = (quantity + (match.2 == nil ? 0 : 0.5)) * scale
            if unit == "h", let minutes = after.prefixMatch(of: #/,? ?(?:and )?(\d+|[a-z]+(?: [a-z]+)?) (?:minutes?|mins?|m)\b/#),
               let amount = number(minutes.1) {
                seconds += amount * 60
                after = after[minutes.range.upperBound...]
            } else if let half = after.prefixMatch(of: #/ and a half\b/#) {
                seconds += scale / 2
                after = after[half.range.upperBound...]
            }
            let total = before.firstMatch(of: #/\ba total of $/#)
            let lead = before[..<(total?.range.lowerBound ?? before.endIndex)]
            let upper = lead.firstMatch(of: inclusive) ?? lead.firstMatch(of: capped)
            let prefix = upper ?? lead.firstMatch(of: strict)
            let suffix = after.prefixMatch(of: maximum)
            let subject = lead[..<(prefix?.range.lowerBound ?? lead.endIndex)]
            let rest = after[(suffix?.range.upperBound ?? after.startIndex)...]
            if subject.contains(#/(?:\b(?:no|not|nothing|never|each|every)|n['’]t) $/#) { continue }
            if total == nil, perEpisode(before: subject, after: rest) { continue }
            if seconds.isFinite, prefix != nil || suffix != nil {
                return .bounded(Self(seconds: seconds, inclusive: upper != nil || prefix == nil))
            }
            if before.contains(#/\b(?:add|include|swap|remove|drop|replace)\b[^,.;!?]*$/#) { continue }
            if before.contains(#/\b(?:about|around|roughly|approximately|make it|(?:extend|change|stretch)(?: it)? to) $/#)
                || rest.prefixMatch(of: #/ (?:road trip|mix|playlist|instead)\b/#) != nil {
                timing = .flexible
            }
        }
        if text.contains(#/\b(?:no (?:time )?limit|(?:ignore|remove|drop) the (?:time )?limit|any length)\b/#) { return .flexible }
        if let pending, timing == .inherit {
            let separate = #/\b(?:(?:new|another|separate|different|second) (?:smart |manual )?|(?:make|build|create) (?:me )?a smart )(?:mix|playlist)\b/#
            if !text.contains(separate) { return .bounded(pending) }
        }
        return timing
    }

    private static func perEpisode(before: Substring, after: Substring) -> Bool {
        if after.prefixMatch(of: #/ (?:each|apiece|per episode|episodes?)\b/#) != nil { return true }
        if after.prefixMatch(of: #/ (?:in )?(?:total|combined|altogether|overall)\b/#) != nil { return false }
        if before.contains(#/\b(?:in|totall?ing|total|combined|mix|playlist|keep it|make it|total (?:time|length|runtime|duration)) ?$/#) { return false }
        return before.contains(#/\b(?:episodes?|add|include)\b[^,.;!?]*$/#)
    }

    private static let quantities: [Substring: Double] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12,
        "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17,
        "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static func number(_ text: Substring) -> Double? {
        if let value = quantities[text] ?? Double(text) { return value }
        let words = text.split(separator: " ")
        guard words.count == 2, let tens = quantities[words[0]], let ones = quantities[words[1]], ones < 10 else { return nil }
        return tens + ones
    }
}
