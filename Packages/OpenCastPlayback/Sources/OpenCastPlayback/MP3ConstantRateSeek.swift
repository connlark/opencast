import Foundation

nonisolated struct MP3ConstantRateSeek {
    // A stitched CBR feed can restart its padding pattern at a splice. The
    // search interval must stay narrower than even the smallest MP3 packet.
    static let tolerance = 8.0

    private let first: MP3Frame
    private let start: Int
    private let stride: Double
    private let end: Int
    private let packetCount: Int
    private let drift: Int

    init(index: MP3PacketIndex, layout: MP3StreamLayout, stride: Double, length: Int, trailer: Data) throws {
        let tag = trailer.suffix(128).starts(with: "TAG".utf8) ? 128 : 0
        let audioEnd = length - tag
        guard let count = index.packetCount(audioEnd: audioEnd), trailer.count == 4096 else {
            throw PauseShorteningError.noAudio
        }
        first = index.first
        start = index.start
        self.stride = stride
        end = audioEnd
        packetCount = count
        drift = stride == first.stride ? Int(Self.tolerance) : 0
        if let valid = layout.valid, valid + layout.priming + layout.remainder != packetCount * first.samples {
            throw PauseShorteningError.noAudio
        }
        _ = try locate(packetCount - 3 ..< packetCount, in: trailer, at: length - trailer.count)
    }

    func anchor(
        for frame: Int, priming: Int, download: ProgressiveMP3Download
    ) async throws -> (frame: Int, byte: Int, data: Data) {
        let scale = PauseShorteningFormat.framesPerSecond / first.rate
        let packet = (frame / scale + priming) / first.samples
        guard packet >= 24, packet < packetCount else { throw PauseShorteningError.noAudio }
        let anchor = packet - 24
        let offset = expectedOffset(anchor) - drift
        let limit = min(end, expectedOffset(packet + 1) + drift)
        var bytes = Data()
        while offset + bytes.count < limit {
            let chunk = try await download.read(at: offset + bytes.count).data
            try Task.checkCancellation()
            guard !chunk.isEmpty else { throw PauseShorteningError.audioEndedEarly }
            bytes.append(chunk)
        }
        let byte = try locate(anchor ..< (packet + 1), in: bytes, at: offset)
        return ((anchor * first.samples - priming) * scale, byte, Data(bytes.dropFirst(byte - offset)))
    }

    private func expectedOffset(_ packet: Int) -> Int {
        start + Int((Double(packet) * stride).rounded())
    }

    private func locate(_ packets: Range<Int>, in bytes: Data, at offset: Int) throws -> Int {
        let expected = expectedOffset(packets.lowerBound)
        return try bytes.withUnsafeBytes { raw in
            var match: Int?
            for candidate in (expected - drift)...(expected + drift) {
                var byte = candidate
                for packet in packets {
                    guard let frame = MP3Frame.parse(raw, byte - offset), first.compatible(frame),
                          frame.bits == first.bits, abs(byte - expectedOffset(packet)) <= drift else { break }
                    byte += frame.size
                    guard packet == packets.upperBound - 1 else { continue }
                    guard byte <= offset + raw.count, abs(byte - expectedOffset(packet + 1)) <= drift,
                          packets.upperBound != packetCount || byte == end else { break }
                    guard match == nil else { throw PauseShorteningError.noAudio }
                    match = candidate
                }
            }
            guard let match else { throw PauseShorteningError.noAudio }
            return match
        }
    }
}
