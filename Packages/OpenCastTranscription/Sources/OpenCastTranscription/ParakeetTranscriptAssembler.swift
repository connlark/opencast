import Foundation

struct ParakeetTranscriptAssembler {
    private let resumeStart: TimeInterval
    private let wordStartMarker: String
    private(set) var segments: [OpenCastTranscriptSegment] = []
    private var group = OpenCastTranscriptSegmentGroup()
    private var groupLastWordStart: TimeInterval?
    private var heldWord: OpenCastTranscriptWord?
    private var throttle = OpenCastLongFormEventThrottle()

    init(resumeStart: TimeInterval, wordStartMarker: String) {
        self.resumeStart = resumeStart
        self.wordStartMarker = wordStartMarker
    }

    /// Returns a checkpoint's completed duration when one is due: the start of the first word
    /// `segments` does not hold.
    mutating func append(_ tokens: [ParakeetToken]) -> TimeInterval? {
        let text = tokens.map { $0.piece.replacing(wordStartMarker, with: "") }.joined()
        guard let first = tokens.first, let last = tokens.last,
              first.start >= resumeStart,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        // The join can move a word's start past its last token's end.
        let word = OpenCastTranscriptWord(start: first.start, end: max(first.start, last.end), text: text)
        guard var previous = heldWord else {
            heldWord = word
            return nil
        }
        previous.end = min(previous.end, word.start)
        heldWord = word
        guard let boundary = add(previous), throttle.shouldEmitCheckpoint(at: boundary) else {
            return nil
        }
        return boundary
    }

    mutating func finish() {
        if let heldWord {
            _ = add(heldWord)
        }
        heldWord = nil
        closeGroup()
    }

    private mutating func add(_ word: OpenCastTranscriptWord) -> TimeInterval? {
        let segment = OpenCastTranscriptSegment(
            id: 0,
            start: word.start,
            end: word.end,
            text: word.text,
            avgLogProbability: 0,
            noSpeechProbability: 0,
            words: [word]
        )
        var boundary: TimeInterval?
        if group.shouldStartNewSegment(beforeAppending: segment) {
            if let groupLastWordStart, word.start > groupLastWordStart {
                boundary = word.start
            }
            closeGroup()
        }
        group.append(segment)
        groupLastWordStart = word.start
        return boundary
    }

    private mutating func closeGroup() {
        guard !group.isEmpty else {
            return
        }
        segments.append(group.makeSegment(id: segments.count))
        group = OpenCastTranscriptSegmentGroup()
        groupLastWordStart = nil
    }
}
