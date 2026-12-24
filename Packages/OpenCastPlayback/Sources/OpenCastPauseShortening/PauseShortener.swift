import Accelerate
import Darwin

/// Takes one continuous stream of 44.1 kHz interleaved stereo Float32, finite
/// samples only. An instance belongs to a single producer queue.
public final class PauseShortener {
    public static let sampleRate = 44_100

    public struct Edit: Equatable {
        public let pause: Range<Int>
        /// Where the blend starts, counted from the start of the stream. Its
        /// second side starts at `sourceFrame + removedFrames`.
        public let sourceFrame: Int
        public let removedFrames: Int
        public let fadeFrames: Int
    }

    public struct Block {
        public let samples: [Float]
        public let source: Range<Int>
        public let edits: [Edit]
    }

    private static let hop = PauseShortener.sampleRate / 100 // 10 ms
    private static let batch = 10
    private static let batchFrames = hop * batch
    private static let pauseLimit = PauseShortener.sampleRate
    public static let maximumBufferedFrames = pauseLimit + batchFrames - hop
    private static let protected = 4 * hop
    private static let fade = 353 // 8 ms
    private static let ramp = (0..<fade).map { i in
        Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fade - 1)))
    }

    private var pcm = [Float](repeating: 0, count: 2 * maximumBufferedFrames)
    private var bypassed = [Bool](repeating: false, count: batch)
    private var features = [Features](repeating: Features(), count: batch)
    private var scratch = [Float](repeating: 0, count: 3 * hop)
    private let tones = PauseToneDetector()
    private var levels = Levels()
    private var sourceStart = 0
    private var held = 0 // already classified, still waiting for the end of a pause
    private var queued = 0 // new, unclassified frames
    private var finished = false

    public init() {}

    /// Bypass keeps every 10 ms window the input touches, even in part.
    public func process(_ stereo: UnsafeBufferPointer<Float>, bypass: Bool = false,
                        emit: (Block) throws -> Void) rethrows {
        precondition(!finished && stereo.count.isMultiple(of: 2))
        var offset = 0
        while offset < stereo.count {
            let n = min(Self.batchFrames - queued, (stereo.count - offset) / 2)
            pcm.withUnsafeMutableBufferPointer { buffer in
                (buffer.baseAddress! + 2 * (held + queued)).update(
                    from: stereo.baseAddress! + offset, count: 2 * n)
            }
            if bypass {
                for i in (queued / Self.hop)...((queued + n - 1) / Self.hop) { bypassed[i] = true }
            }
            offset += n * 2
            queued += n
            if queued == Self.batchFrames { try drain(final: false, emit: emit) }
        }
    }

    /// A last window shorter than 10 ms passes through unclassified.
    public func finish(emit: (Block) throws -> Void) rethrows {
        finished = true
        if queued + held > 0 { try drain(final: true, emit: emit) }
    }

    private func drain(final: Bool, emit: (Block) throws -> Void) rethrows {
        let total = held + queued
        let windows = queued / Self.hop
        var edits: [Edit] = []
        pcm.withUnsafeBufferPointer { buffer in
            let input = buffer.baseAddress!
            for i in 0..<windows {
                let start = held + i * Self.hop
                let f = Features(input + start * 2, scratch: &scratch)
                features[i] = f
                if !bypassed[i] { levels.push(f) }
            }
            let gate = levels.thresholds()
            tones.updateReference(levels.voicePower)
            var quiet = held
            for i in 0..<windows {
                let start = held + i * Self.hop
                let eligible = !bypassed[i] && gate.contains(features[i])
                bypassed[i] = false
                if eligible {
                    quiet += Self.hop
                    if quiet < Self.pauseLimit { continue }
                }
                if quiet > Self.protected {
                    let end = eligible ? start + Self.hop : start
                    if let edit = plan(input, start: end - quiet, frames: quiet) {
                        edits.append(edit)
                    }
                }
                quiet = 0
            }
            if final, quiet > Self.protected,
               let edit = plan(input, start: held + windows * Self.hop - quiet, frames: quiet) {
                edits.append(edit)
            }
            held = final ? 0 : quiet
        }
        queued = 0
        let consumed = total - held
        guard consumed > 0 else { return }
        let output = render(frames: consumed, edits: edits)
        if held > 0 {
            pcm.withUnsafeMutableBufferPointer { buffer in
                let p = buffer.baseAddress!
                _ = memmove(p, p + consumed * 2, held * 2 * MemoryLayout<Float>.stride)
            }
        }
        let start = sourceStart
        sourceStart += consumed
        try emit(Block(samples: output, source: start..<sourceStart, edits: edits))
    }

    private struct Features {
        var power: Float = 0
        var peak: Float = 0
        var detail: Float = 0

        init() {}

        init(_ samples: UnsafePointer<Float>, scratch: inout [Float]) {
            // Keep the louder side. A mono sum could cancel opposite-polarity speech.
            let n = vDSP_Length(hop)
            var l: Float = 0, r: Float = 0
            vDSP_maxmgv(samples, 1, &peak, n * 2)
            scratch.withUnsafeMutableBufferPointer { work in
                let a = work.baseAddress!, b = a + hop, diff = b + hop
                var split = DSPSplitComplex(realp: a, imagp: b)
                samples.withMemoryRebound(to: DSPComplex.self, capacity: hop) {
                    vDSP_ctoz($0, 2, &split, 1, n)
                }
                vDSP_measqv(a, 1, &l, n)
                vDSP_measqv(b, 1, &r, n)
                power = max(l, r)
                // First differences emphasize fricatives and breath noise.
                vDSP_vsub(a, 1, a + 1, 1, diff, 1, n - 1)
                vDSP_measqv(diff, 1, &l, n - 1)
                vDSP_vsub(b, 1, b + 1, 1, diff, 1, n - 1)
                vDSP_measqv(diff, 1, &r, n - 1)
            }
            detail = max(l, r)
        }

        func contains(_ signal: Features) -> Bool {
            signal.peak == 0 ||
                (signal.power < power && signal.peak < peak && signal.detail < detail)
        }
    }

    private struct History {
        private static let capacity = 600 // 6 s
        private var recent = [Float](repeating: 0, count: capacity)
        private var sorted: [Float] = []
        private var next = 0

        init() { sorted.reserveCapacity(Self.capacity) }

        private func insertionIndex(_ value: Float) -> Int {
            var lo = 0, hi = sorted.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if sorted[mid] < value { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        mutating func push(_ value: Float) {
            guard value.isFinite else { return }
            if sorted.count == Self.capacity {
                if recent[next] == value {
                    next = (next + 1) % Self.capacity
                    return
                }
                sorted.remove(at: insertionIndex(recent[next]))
            }
            sorted.insert(value, at: insertionIndex(value))
            recent[next] = value
            next = (next + 1) % Self.capacity
        }

        func percentile(_ percent: Int) -> Float {
            sorted.isEmpty ? 0 : sorted[(sorted.count - 1) * percent / 100]
        }
    }

    private struct Levels {
        private var powers = History()
        private var details = History()

        mutating func push(_ f: Features) {
            powers.push(f.power)
            details.push(f.detail)
        }

        private func powerRatio(_ dB: Float) -> Float { __exp10f(dB / 10) }

        var voicePower: Float { powers.percentile(85) }

        func thresholds() -> Features {
            let voice = voicePower, floor = powers.percentile(8)
            // A steady bed gives no reliable speech reference. Zero limits
            // still admit digital silence.
            guard floor < voice * powerRatio(-24) else { return Features() }
            let detailFloor = details.percentile(8)
            var limits = Features()
            // Room tone raises the limits only within a bounded range below speech.
            limits.power = min(voice * powerRatio(-26), max(voice * powerRatio(-32), floor * powerRatio(9)))
            limits.detail = min(voice * powerRatio(-32), max(voice * powerRatio(-42), detailFloor * powerRatio(7)))
            limits.peak = sqrt(limits.power * powerRatio(11))
            return limits
        }
    }

    private func plan(_ audio: UnsafePointer<Float>, start: Int, frames: Int) -> Edit? {
        let safe = tones.editable(audio + start * 2, origin: sourceStart + start, frames: frames, voicePower: levels.voicePower)
        guard safe.count > Self.protected else { return nil }
        let start = start + safe.lowerBound
        let frames = safe.count
        let origin = sourceStart + start
        let removed = ((frames - Self.protected) * 85 + 50) / 100
        let retained = frames - removed
        let center = start + (retained - Self.fade) / 2
        let radius = min(3 * Self.hop, (retained - Self.protected) / 2)
        var best = center
        var bestPower = Float.infinity
        // Search near the midpoint for a quiet pair of 8 ms splice windows.
        let step = 88
        for delta in -(radius / step)...(radius / step) {
            let at = center + delta * step
            var a: Float = 0, b: Float = 0
            vDSP_svesq(audio + at * 2, 1, &a, vDSP_Length(Self.fade * 2))
            vDSP_svesq(audio + (at + removed) * 2, 1, &b, vDSP_Length(Self.fade * 2))
            let score = (a + b) * (1 + 0.01 * Float(abs(delta)))
            if score < bestPower || (score == bestPower && delta == 0) {
                bestPower = score
                best = at
            }
        }
        return Edit(pause: origin..<(origin + frames), sourceFrame: sourceStart + best,
                    removedFrames: removed, fadeFrames: Self.fade)
    }

    private func render(frames: Int, edits: [Edit]) -> [Float] {
        let outputFrames = frames - edits.reduce(0) { $0 + $1.removedFrames }
        return pcm.withUnsafeBufferPointer { buffer in
            let input = buffer.baseAddress!
            return Array(unsafeUninitializedCapacity: 2 * outputFrames) { result, count in
                let out = result.baseAddress!
                var src = 0, dst = 0
                for edit in edits {
                    let at = (edit.sourceFrame - sourceStart) * 2
                    (out + dst).initialize(from: input + src, count: at - src)
                    dst += at - src
                    let next = at + edit.removedFrames * 2
                    for i in 0..<Self.fade {
                        let weight = Self.ramp[i]
                        for ch in 0..<2 {
                            let j = i * 2 + ch
                            out[dst + j] = input[at + j] * (1 - weight) + input[next + j] * weight
                        }
                    }
                    dst += 2 * Self.fade
                    src = next + 2 * Self.fade
                }
                (out + dst).initialize(from: input + src, count: frames * 2 - src)
                count = dst + frames * 2 - src
            }
        }
    }
}
