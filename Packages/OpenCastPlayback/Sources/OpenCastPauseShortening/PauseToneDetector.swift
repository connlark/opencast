import Accelerate

final class PauseToneDetector {
    private static let logSize: vDSP_Length = 11
    private static let size = 1 << logSize // 46.4 ms at 44.1 kHz
    private static let n = vDSP_Length(size)
    private static let window: [Float] = {
        var w = [Float](repeating: 0, count: size)
        vDSP_hann_window(&w, n, Int32(vDSP_HANN_DENORM))
        return w
    }()

    private let fft = vDSP_create_fftsetup(logSize, FFTRadix(kFFTRadix2))!
    private var real = [Float](repeating: 0, count: size)
    private var imag = [Float](repeating: 0, count: size)
    private var spectrum = [Float](repeating: 0, count: size)
    private var tailEnd = 0

    deinit { vDSP_destroy_fftsetup(fft) }

    private func protects(_ audio: UnsafePointer<Float>, origin: Int, frames: Int, voicePower: Float) -> Bool {
        let count = frames / Self.size
        let inTail = origin < tailEnd
        guard count >= (inTail ? 1 : 2), voicePower > 0 else { return false }

        // The unscaled complex FFT multiplies energy by N, and a periodic Hann
        // window has mean square 3/8. The 2 is for two channels.
        let scale = 2 * Float(Self.size) * 0.375 * voicePower
        let strong = scale * 0.00025118864 // -36 dB
        let minimum = inTail ? scale * 0.00003981072 : strong // -44 dB during decay
        var previous: Int?
        var decay = false
        for i in 0..<count {
            let start = i * (frames - Self.size) / max(1, count - 1)
            let p = audio + 2 * start
            // The window only lowers energy, so below `minimum` the FFT cannot pass.
            var energy: Float = 0
            vDSP_svesq(p, 1, &energy, 2 * Self.n)
            guard energy >= minimum else { previous = nil; continue }
            let (bin, power, total) = strongestBand(p)
            if power >= strong * Float(Self.size), power >= total * 0.25 {
                if let previous, abs(bin - previous) <= 1 {
                    tailEnd = origin + frames + 2 * PauseShortener.sampleRate
                    return true
                }
                previous = bin
            } else {
                previous = nil
            }
            // Short, fading notes may only fill one window. They can protect
            // a splice during the next two seconds but cannot renew the timer.
            if inTail, power >= minimum * Float(Self.size), power >= total * 0.20 {
                decay = true
            }
        }
        return decay
    }

    private var reference: Float = 0

    // Call once per 100 ms: the decay is 0.5 dB/s, with at most 6 dB of lag. A
    // voice estimate that falls during a long pause must not turn a fading note
    // into a fresh attack.
    func updateReference(_ voice: Float) {
        reference = min(voice * 4, max(voice, reference * 0.9885531))
    }

    func editable(_ audio: UnsafePointer<Float>, origin: Int, frames: Int, voicePower: Float) -> Range<Int> {
        guard protects(audio, origin: origin, frames: frames, voicePower: voicePower) else { return 0..<frames }
        guard frames >= PauseShortener.sampleRate / 2 else { return 0..<0 }

        let count = frames / Self.size
        let threshold = 2 * Float(Self.size) * 0.375 * reference * 0.00025118864 // -36 dB
        var previous: (bin: Int, start: Int, clear: Bool)?
        var first = frames
        var last = 0
        for i in 0..<count {
            let start = i * (frames - Self.size) / (count - 1)
            let p = audio + 2 * start
            var energy: Float = 0
            vDSP_svesq(p, 1, &energy, 2 * Self.n)
            guard energy >= threshold * 0.15848932 else { previous = nil; continue }
            let (bin, power, total) = strongestBand(p)
            let clear = power >= total * 0.75
            // A concentrated pitch can stay audible further into a fade.
            let required = threshold * Float(Self.size) * (clear ? 0.15848932 : 1)
            guard power >= required, power >= total * 0.25 else { previous = nil; continue }
            if let previous, previous.bin == bin ||
                (clear && previous.clear && abs(previous.bin - bin) == 1) {
                first = min(first, previous.start)
                last = start + Self.size
            }
            previous = (bin, start, clear)
        }
        guard last > 0 else { return 0..<frames }
        // Keep the attack, the interval between notes and 300 ms of decay.
        let left = max(0, first - Self.size)
        let right = min(frames, last + 3 * PauseShortener.sampleRate / 10)
        // A small extra edit at the boundary of a note buys little time.
        let candidate = left > frames - right ? 0..<left : right..<frames
        return candidate.count >= PauseShortener.sampleRate / 5 ? candidate : 0..<0
    }

    private func strongestBand(_ p: UnsafePointer<Float>) -> (Int, Float, Float) {
        // Pack left and right as real and imaginary parts. Adding powers
        // at +k and -k cancels cross terms, even for opposite-polarity audio.
        vDSP_vmul(p, 2, Self.window, 1, &real, 1, Self.n)
        vDSP_vmul(p + 1, 2, Self.window, 1, &imag, 1, Self.n)
        real.withUnsafeMutableBufferPointer { r in
            imag.withUnsafeMutableBufferPointer { i in
                var z = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zip(fft, &z, 1, Self.logSize, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&z, 1, &spectrum, 1, Self.n)
            }
        }
        var total: Float = 0
        vDSP_sve(spectrum, 1, &total, Self.n)
        // Sum three adjacent bins to cover the main lobe of the window.
        // Search roughly 150 Hz to 4 kHz, avoiding DC and mains hum.
        var best = 0
        var power: Float = 0
        var a = spectrum[6] + spectrum[Self.size - 6]
        var b = spectrum[7] + spectrum[Self.size - 7]
        for k in 7...185 {
            let c = spectrum[k + 1] + spectrum[Self.size - k - 1]
            if a + b + c > power {
                best = k
                power = a + b + c
            }
            a = b
            b = c
        }
        return (best, power, total)
    }
}
