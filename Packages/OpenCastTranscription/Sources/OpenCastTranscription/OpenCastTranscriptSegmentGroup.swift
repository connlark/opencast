import Foundation

struct OpenCastTranscriptSegmentGroup: Sendable {
    private static let maxGap: TimeInterval = 0.85
    private static let maxDuration: TimeInterval = 8
    private static let maxWordCount = 28
    private static let maxCharacterCount = 180
    private static let terminalCharacters = CharacterSet(charactersIn: ".?!")

    private var start: TimeInterval = 0
    private var end: TimeInterval = 0
    private var parts: [String] = []
    private var words: [OpenCastTranscriptWord] = []
    private var hasCompleteWordCoverage = true
    private var weightedConfidenceTotal: Double = 0
    private var weightedNoSpeechTotal: Double = 0
    private var weightTotal: Double = 0
    private var wordCount = 0
    private var characterCount = 0

    var isEmpty: Bool {
        parts.isEmpty
    }

    mutating func append(_ segment: OpenCastTranscriptSegment) {
        let segmentWordCount = Self.wordCount(in: segment.text)
        let segmentCharacterCount = segment.text.count
        let weight = max(segment.end - segment.start, 0.01)

        if isEmpty {
            start = segment.start
            end = segment.end
        } else {
            end = max(end, segment.end)
        }

        parts.append(segment.text)
        if let segmentWords = segment.words {
            words.append(contentsOf: segmentWords)
        } else {
            hasCompleteWordCoverage = false
        }
        weightedConfidenceTotal += segment.avgLogProbability * weight
        weightedNoSpeechTotal += segment.noSpeechProbability * weight
        weightTotal += weight
        wordCount += segmentWordCount
        characterCount += segmentCharacterCount
    }

    func shouldStartNewSegment(beforeAppending segment: OpenCastTranscriptSegment) -> Bool {
        guard !isEmpty else {
            return false
        }

        let gap = segment.start - end
        let proposedDuration = max(end, segment.end) - start
        let proposedWordCount = wordCount + Self.wordCount(in: segment.text)
        let proposedCharacterCount = characterCount + segment.text.count + 1

        return gap > Self.maxGap
            || hasTerminalBoundary
            || proposedDuration > Self.maxDuration
            || proposedWordCount > Self.maxWordCount
            || proposedCharacterCount > Self.maxCharacterCount
    }

    func makeSegment(id: Int) -> OpenCastTranscriptSegment {
        OpenCastTranscriptSegment(
            id: id,
            start: start,
            end: end,
            text: Self.joinedText(parts),
            avgLogProbability: weightTotal > 0 ? weightedConfidenceTotal / weightTotal : 0,
            noSpeechProbability: weightTotal > 0 ? weightedNoSpeechTotal / weightTotal : 0,
            words: hasCompleteWordCoverage && !words.isEmpty ? words : nil
        )
    }

    private var hasTerminalBoundary: Bool {
        guard let lastScalar = parts.last?.unicodeScalars.last else {
            return false
        }
        return Self.terminalCharacters.contains(lastScalar)
    }

    private static func wordCount(in text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    private static func joinedText(_ parts: [String]) -> String {
        parts.reduce(into: "") { result, part in
            guard !part.isEmpty else {
                return
            }
            if result.isEmpty || part.unicodeScalars.allSatisfy(Self.isAttachedPunctuation) {
                result += part
            } else {
                result += " " + part
            }
        }
    }

    private static func isAttachedPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet(charactersIn: ".,;:!?)]}%").contains(scalar)
    }
}
