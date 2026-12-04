import Foundation

enum ParakeetWindowJoin {
    static let anchorTolerance = 0.24

    private typealias Candidate = (index: Int, key: String, start: Double)

    static func words(from tokens: [ParakeetToken], wordStartMarker: String) -> [[ParakeetToken]] {
        var words: [[ParakeetToken]] = []
        for token in tokens {
            if token.piece.hasPrefix(wordStartMarker) || words.isEmpty {
                words.append([token])
            } else {
                words[words.count - 1].append(token)
            }
        }
        return words
    }

    /// A later word timed before the word ahead of it takes that word's start: the windows time the
    /// same speech up to the tolerance apart, and a resumed run drops every word that starts before
    /// its resume point.
    static func join(
        _ earlier: [[ParakeetToken]],
        _ later: [[ParakeetToken]],
        overlap: ClosedRange<Double>
    ) -> (earlier: ArraySlice<[ParakeetToken]>, later: [[ParakeetToken]]) {
        let cut = cut(earlier, later, overlap: overlap)
        var start = earlier[..<cut.earlierCount].last?[0].start ?? -.infinity
        var following = Array(later[cut.laterStart...])
        for index in following.indices {
            start = max(start, following[index][0].start)
            following[index][0].start = start
        }
        return (earlier[..<cut.earlierCount], following)
    }

    private static func cut(
        _ earlier: [[ParakeetToken]],
        _ later: [[ParakeetToken]],
        overlap: ClosedRange<Double>
    ) -> (earlierCount: Int, laterStart: Int) {
        let middle = (overlap.lowerBound + overlap.upperBound) / 2
        func candidates(_ window: [[ParakeetToken]], where isCandidate: ([ParakeetToken]) -> Bool) -> [Candidate] {
            window.indices.filter { isCandidate(window[$0]) }.map { ($0, anchorKey(window[$0]), window[$0][0].start) }
        }
        let pairs = pairsInSomeLongestMatching(
            candidates(earlier) { $0[0].start >= overlap.lowerBound && $0[$0.count - 1].end < overlap.upperBound },
            candidates(later) { $0[0].start > overlap.lowerBound }
        )
        // In whole microseconds, so pairs the frame grid puts equally near compare equal.
        func microseconds(_ seconds: Double) -> Int { Int((abs(seconds) * 1_000_000).rounded()) }
        func rank(_ pair: (earlier: Candidate, later: Candidate)) -> (Int, Int, Int, Int) {
            (
                microseconds(pair.earlier.start - middle),
                microseconds(pair.earlier.start - pair.later.start),
                pair.earlier.index,
                pair.later.index
            )
        }
        if let anchor = pairs.min(by: { rank($0) < rank($1) }) {
            return (anchor.earlier.index + 1, anchor.later.index + 1)
        }
        return (
            earlier.firstIndex { $0[0].start >= middle } ?? earlier.count,
            later.firstIndex { $0[0].start >= middle } ?? later.count
        )
    }

    private static func pairsInSomeLongestMatching(
        _ earlier: [Candidate],
        _ later: [Candidate]
    ) -> [(earlier: Candidate, later: Candidate)] {
        func canPair(_ i: Int, _ j: Int) -> Bool {
            !earlier[i].key.isEmpty && earlier[i].key == later[j].key
                && abs(earlier[i].start - later[j].start) <= anchorTolerance
        }
        let table = Array(repeating: Array(repeating: 0, count: later.count + 1), count: earlier.count + 1)
        var before = table
        for i in earlier.indices {
            for j in later.indices {
                before[i + 1][j + 1] = max(before[i][j + 1], before[i + 1][j], canPair(i, j) ? before[i][j] + 1 : 0)
            }
        }
        var after = table
        for i in earlier.indices.reversed() {
            for j in later.indices.reversed() {
                after[i][j] = max(after[i + 1][j], after[i][j + 1], canPair(i, j) ? after[i + 1][j + 1] + 1 : 0)
            }
        }
        return earlier.indices.flatMap { i in
            later.indices
                .filter { j in canPair(i, j) && before[i][j] + 1 + after[i + 1][j + 1] == after[0][0] }
                .map { j in (earlier[i], later[j]) }
        }
    }

    private static func anchorKey(_ word: [ParakeetToken]) -> String {
        String(word.map(\.piece).joined().lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
