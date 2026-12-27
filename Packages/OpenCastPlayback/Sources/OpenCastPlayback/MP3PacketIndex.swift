import Foundation

nonisolated struct MP3Frame {
    private static let mpeg1Rates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    private static let mpeg2Rates = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]

    let rate: Int
    let bits: Int
    let samples: Int
    let channels: Int
    let padding: Int
    var stride: Double { Double(samples * bits) / Double(rate * 8) }
    var size: Int { Int(stride) + padding }

    static func parse(_ d: UnsafeRawBufferPointer, _ i: Int) -> Self? {
        guard i >= 0, i + 4 <= d.count, d[i] == 255, d[i + 1] & 0xe6 == 0xe2 else { return nil }
        let v = (d[i + 1] >> 3) & 3
        let k = Int(d[i + 2] >> 4), r = Int((d[i + 2] >> 2) & 3)
        guard v == 3 || v == 2, r == 0, k > 0, k < 15 else { return nil }
        let kbps = v == 3 ? mpeg1Rates[k] : mpeg2Rates[k]
        return Self(rate: v == 3 ? 44100 : 22050,
                    bits: kbps * 1000, samples: v == 3 ? 1152 : 576,
                    channels: d[i + 3] >> 6 == 3 ? 1 : 2, padding: Int((d[i + 2] >> 1) & 1))
    }

    func compatible(_ other: Self) -> Bool {
        rate == other.rate && samples == other.samples && channels == other.channels
    }
}

nonisolated final class MP3PacketIndex {
    static let strideSample = 50

    let start: Int
    let first: MP3Frame
    private var offsets: [Int] = []
    private(set) var count = 0
    private var constantBitRate = true
    private var uniformSize = true
    private var next: Int
    private var carry = [UInt8]()
    private(set) var indexing = true
    var channels: Int { first.channels }
    var scale: Int { PauseShorteningFormat.framesPerSecond / first.rate }

    static func tagLength(_ data: Data) throws -> Int {
        guard data.count >= 10 else { throw PauseShorteningError.noAudio }
        guard data.starts(with: [73, 68, 51]) else { return 0 }
        guard (3 ... 4).contains(data[3]), data[5] & 31 == 0, data[6 ..< 10].allSatisfy({ $0 < 128 })
        else { throw PauseShorteningError.noAudio }
        return 10 + data[6 ..< 10].reduce(0) { ($0 << 7) | Int($1) }
    }

    init(start: Int, prefix: Data) throws {
        self.start = start
        next = start
        first = try prefix.withUnsafeBytes { raw in
            guard let first = MP3Frame.parse(raw, 0),
                  let second = MP3Frame.parse(raw, first.size), first.compatible(second) else {
                throw PauseShorteningError.noAudio
            }
            return first
        }
    }

    func index(_ data: Data, at offset: Int) {
        guard indexing, next >= offset - carry.count, next < offset + data.count else { return }
        if !carry.isEmpty {
            let needed = 4 - carry.count
            carry.append(contentsOf: data.prefix(needed))
            if carry.count < 4 { return }
            let f = carry.withUnsafeBytes { MP3Frame.parse($0, 0) }
            carry.removeAll(keepingCapacity: true)
            guard advance(f) else { return }
        }
        data.withUnsafeBytes { raw in
            while next < offset + data.count {
                let i = next - offset
                if i + 4 > raw.count {
                    carry.append(contentsOf: raw[i...])
                    break
                }
                guard advance(MP3Frame.parse(raw, i)) else { break }
            }
        }
    }

    private func advance(_ frame: MP3Frame?) -> Bool {
        guard let frame, first.compatible(frame) else { indexing = false; return false }
        if frame.bits != first.bits { constantBitRate = false }
        if frame.size != first.size { uniformSize = false }
        if count % 32 == 0 { offsets.append(next) }
        next += frame.size
        count += 1
        return true
    }

    // At these sample rates a full padding cycle lasts at most 49 packets.
    var constantStride: Double? {
        guard indexing, constantBitRate, count >= Self.strideSample else { return nil }
        let stride = uniformSize ? Double(first.size) : first.stride
        guard abs(Double(next - start) - Double(count) * stride) <= MP3ConstantRateSeek.tolerance else { return nil }
        return stride
    }

    func packetCount(audioEnd: Int) -> Int? {
        guard let stride = constantStride, audioEnd > start else { return nil }
        let bytes = audioEnd - start
        let packets = Int((Double(bytes) / stride).rounded())
        let tolerance = uniformSize ? 0 : Int(MP3ConstantRateSeek.tolerance)
        guard packets >= count, abs(Int((Double(packets) * stride).rounded()) - bytes) <= tolerance else {
            return nil
        }
        return packets
    }

    // A 128-byte ID3v1 trailer is optional. A short stride can make both
    // lengths plausible, so only use an unambiguous count without reading it.
    func estimatedPacketCount(length: Int) -> Int? {
        let plain = packetCount(audioEnd: length)
        let tagged = packetCount(audioEnd: length - 128)
        return plain != nil && tagged != nil ? nil : plain ?? tagged
    }

    func covers(frame: Int, priming: Int) -> Bool {
        frame == 0 || frame / scale + priming < count * first.samples
    }

    func anchor(for frame: Int, priming: Int) throws -> (frame: Int, byte: Int) {
        // Seek early enough to refill the decoder's bit reservoir and filter history.
        let skipTo = max(0, frame / scale + priming - 24 * first.samples)
        let index = skipTo / first.samples / 32
        if index == 0 { return (-priming * scale, start) }
        guard offsets.indices.contains(index) else { throw PauseShorteningError.noAudio }
        return ((index * 32 * first.samples - priming) * scale, offsets[index])
    }
}
