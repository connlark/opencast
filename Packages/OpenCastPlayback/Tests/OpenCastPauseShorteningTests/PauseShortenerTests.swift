import Darwin
import OpenCastPauseShortening
import Testing

struct PauseShortenerTests {
    @Test("Speech and gaps of up to 40 ms pass through unchanged", arguments: [0, 1, 2, 3, 4])
    func shortGapsPassThrough(windows: Int) {
        let input = tone(15) + silence(windows) + tone(9)
        let result = shorten(input)
        #expect(result.edits.isEmpty)
        // Compared outside #expect, which prints both arrays in full when it fails.
        let isUnchanged = result.samples == input
        #expect(isUnchanged)
    }

    @Test("A pause keeps 40 ms plus 15% of the rest, with 16 ms untouched on each side of the splice")
    func longPauseIsShortened() throws {
        let result = shorten(tone(15) + silence(50) + tone(9))
        #expect(result.edits.map(\.pause) == [6_615..<28_665])
        let edit = try #require(result.edits.first)
        #expect(edit.removedFrames == 17_243)
        #expect(edit.sourceFrame >= 7_320)
        #expect(edit.sourceFrame + edit.removedFrames + edit.fadeFrames <= 27_960)
    }

    @Test("A faint hiss in one channel splits a pause and stays whole")
    func faintHissInOneChannelIsKept() {
        // Its power is under the pause limit. Only its first differences are not.
        var hiss = silence(6)
        for frame in 0..<(hiss.count / 2) { hiss[2 * frame + 1] = frame % 2 == 0 ? 0.001 : -0.001 }
        let result = shorten(tone(30) + silence(15) + hiss + silence(18) + tone(12))
        #expect(result.edits.map(\.pause) == [13_230..<19_845, 22_491..<30_429])
        let isWhole = result.samples.dropFirst(31_444).starts(with: hiss)
        #expect(isWhole)
    }

    @Test("Speech with opposite channel polarity splits a pause and stays whole")
    func oppositePolaritySpeechIsKept() {
        let word = tone(6)
        let result = shorten(tone(30) + silence(15) + word + silence(18) + tone(12))
        #expect(result.edits.map(\.pause) == [13_230..<19_845, 22_491..<30_429])
        let isWhole = result.samples.dropFirst(31_444).starts(with: word)
        #expect(isWhole)
    }

    @Test(
        "A sustained quiet note stays whole at any level and channel balance",
        arguments: zip([-1, 0, 1] as [Float], [1, 0.125, 1.5] as [Float])
    )
    func sustainedQuietNoteIsKept(leftGain: Float, gain: Float) {
        var note = tone(18, amplitude: 0.005)
        for left in stride(from: 0, to: note.count, by: 2) { note[left] *= leftGain }
        let input = (tone(40) + note + tone(20)).map { $0 * gain }
        let result = shorten(input)
        #expect(result.edits.isEmpty)
        let isUnchanged = result.samples == input
        #expect(isUnchanged)
    }

    @Test("A quiet note still undecided at the end of the stream stays whole")
    func trailingQuietNoteIsKept() {
        let input = tone(40) + tone(18, amplitude: 0.005)
        let isUnchanged = shorten(input).samples == input
        #expect(isUnchanged)
    }

    @Test("A decaying note is kept for two seconds after a sustained one, then shortens")
    func noteDecayProtectionExpires() {
        let decay = tone(8, amplitude: 0.002)
        let input = tone(40) + tone(18, amplitude: 0.005) + tone(10)
            + decay + tone(10) + silence(20)
            + tone(200) + decay + tone(10)
        #expect(shorten(input).edits.map(\.pause) == [37_926..<46_746, 134_946..<138_474])
    }

    @Test("Room noise shortens the same way at any recording level", arguments: [0.125, 1.5] as [Float])
    func roomNoiseIsGainIndependent(gain: Float) {
        let input = tone(40) + roomNoise(18) + tone(20)
        let normal = shorten(input)
        #expect(normal.edits.map(\.pause) == [17_640..<25_578])
        #expect(shorten(input.map { $0 * gain }).edits == normal.edits)
    }

    @Test("Noise close to the level of the sound around it stays whole")
    func lowContrastIsKept() {
        let input = tone(60, amplitude: 0.02) + roomNoise(18) + tone(30, amplitude: 0.02)
        let isUnchanged = shorten(input).samples == input
        #expect(isUnchanged)
    }

    @Test("A splice blends gradually across 8 ms, alike in both channels, and leaves the audio around it unchanged")
    func crossfadeIsLinked() throws {
        let input = tone(30) + level(12, 0.001) + level(12, -0.001) + tone(20)
        let result = shorten(input)
        let edit = try #require(result.edits.first)
        let blend = edit.sourceFrame..<(edit.sourceFrame + edit.fadeFrames)
        let isUnchangedBefore = result.samples.prefix(2 * blend.lowerBound) == input.prefix(2 * blend.lowerBound)
        let isUnchangedAfter = result.samples.dropFirst(2 * blend.upperBound)
            == input.dropFirst(2 * (blend.upperBound + edit.removedFrames))
        #expect(isUnchangedBefore)
        #expect(isUnchangedAfter)
        let left = blend.map { result.samples[2 * $0] }
        #expect(left.first == 0.001)
        #expect(left.last == -0.001)
        #expect(zip(left, left.dropFirst()).allSatisfy { abs($0 - $1) < 0.000_01 })
        #expect(blend.allSatisfy { result.samples[2 * $0] == -result.samples[2 * $0 + 1] })
    }

    @Test("Bypassing one frame keeps the whole 10 ms window around it")
    func bypassKeepsItsWindow() {
        let shortener = PauseShortener()
        var result = Result()
        silence(20).withUnsafeBufferPointer { input in
            shortener.process(UnsafeBufferPointer(rebasing: input[..<7_984])) { result.accept($0) }
            shortener.process(UnsafeBufferPointer(rebasing: input[7_984..<7_986]), bypass: true) { result.accept($0) }
            shortener.process(UnsafeBufferPointer(rebasing: input[7_986...])) { result.accept($0) }
        }
        shortener.finish { result.accept($0) }
        #expect(result.edits.map(\.pause) == [0..<3_969, 4_410..<8_820])
    }

    @Test("A stream that ends inside a window is not padded", arguments: [0, 1, 102, 440, 441, 1_764, 2_204])
    func endOfStreamIsNotPadded(frames: Int) {
        let input = [Float](repeating: 0, count: 2 * frames)
        let isUnchanged = shorten(input).samples == input
        #expect(isUnchanged)
    }

    @Test(
        "Chunk size changes neither the audio nor the edits",
        arguments: [129, 441, 1_024, 4_410, 8_191, 377_497]
    )
    func chunkSizeDoesNotMatter(chunk: Int) {
        // Longer than the six-second level history, then a pause over one second.
        let input = Array(repeating: tone(14) + silence(8), count: 29).flatMap(\.self) + silence(218) + [0.3, -0.2]
        let expected = shorten(input)
        #expect(expected.samples.suffix(2) == [0.3, -0.2])
        #expect(expected.edits.contains { $0.pause.count == 44_100 })
        let result = shorten(input, chunk: chunk)
        let isSameAudio = result.samples == expected.samples
        #expect(isSameAudio)
        #expect(result.edits == expected.edits)
    }

    @Test("A long pause that starts with a quiet note shortens after the note")
    func longPauseAfterNoteIsShortened() throws {
        let result = shorten(tone(50) + tone(18, amplitude: 0.004) + silence(72) + tone(20))
        #expect(result.edits.count == 1)
        let edit = try #require(result.edits.first)
        #expect(edit.pause.lowerBound >= 29_988)
        #expect(edit.removedFrames > 6_615)
    }

    @Test("A long pause that ends with a quiet note shortens before the note")
    func longPauseBeforeNoteIsShortened() throws {
        let result = shorten(tone(50) + silence(72) + tone(18, amplitude: 0.004) + tone(20))
        #expect(result.edits.count == 1)
        let edit = try #require(result.edits.first)
        #expect(edit.pause.upperBound <= 53_802)
        #expect(edit.removedFrames > 6_615)
    }

    @Test("Silence between two quiet notes is kept")
    func silenceBetweenNotesIsKept() {
        let note = tone(20, amplitude: 0.004)
        let input = tone(90) + note + silence(50) + note + tone(20)
        let result = shorten(input)
        #expect(result.edits.isEmpty)
        let isUnchanged = result.samples == input
        #expect(isUnchanged)
    }

    @Test("A long steady quiet tone is kept")
    func longSteadyToneIsKept() {
        let input = tone(90) + tone(90, amplitude: 0.004) + tone(20)
        let result = shorten(input)
        #expect(result.edits.isEmpty)
        let isUnchanged = result.samples == input
        #expect(isUnchanged)
    }

    private struct Result {
        var samples: [Float] = []
        var edits: [PauseShortener.Edit] = []
        var end = 0

        mutating func accept(_ block: PauseShortener.Block) {
            #expect(block.source.lowerBound == end)
            #expect(block.samples.count / 2 + block.edits.reduce(0) { $0 + $1.removedFrames } == block.source.count)
            end = block.source.upperBound
            samples += block.samples
            edits += block.edits
        }
    }

    private func shorten(_ samples: [Float], chunk: Int = 8_192) -> Result {
        let shortener = PauseShortener()
        var result = Result()
        samples.withUnsafeBufferPointer { input in
            for start in stride(from: 0, to: input.count, by: 2 * chunk) {
                let end = min(start + 2 * chunk, input.count)
                shortener.process(UnsafeBufferPointer(rebasing: input[start..<end])) { result.accept($0) }
                #expect(end / 2 - result.end <= PauseShortener.maximumBufferedFrames)
            }
        }
        shortener.finish { result.accept($0) }
        shortener.finish { _ in Issue.record("A second finish emitted a block") }
        #expect(result.end == samples.count / 2)
        return result
    }

    // One window is 10 ms, 441 frames.
    private func tone(_ windows: Int, amplitude: Float = 0.2) -> [Float] {
        let cycle = (0..<441).flatMap { i -> [Float] in
            let x = amplitude * Float(sin(4 * Double.pi * Double(i) / 441))
            return [x, -x]
        }
        return Array(repeating: cycle, count: windows).flatMap(\.self)
    }

    private func level(_ windows: Int, _ value: Float) -> [Float] {
        Array(repeating: [value, -value], count: 441 * windows).flatMap(\.self)
    }

    private func silence(_ windows: Int) -> [Float] {
        [Float](repeating: 0, count: 2 * 441 * windows)
    }

    private func roomNoise(_ windows: Int) -> [Float] {
        var noise = silence(windows)
        var seed: UInt32 = 42
        var sample: Float = 0
        for frame in 0..<(441 * windows) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            sample = 0.9 * sample + 0.002 * Float(Int32(bitPattern: seed)) / Float(Int32.max)
            noise[2 * frame] = sample
            noise[2 * frame + 1] = sample
        }
        return noise
    }
}
