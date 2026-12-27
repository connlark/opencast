import Foundation

nonisolated final class GrowingMP3Reader {
    private let download: ProgressiveMP3Download
    private var index: MP3PacketIndex?
    private var layout: MP3StreamLayout?
    private var indexedThrough = 0
    private var length = 0
    private var seekTable: MP3ConstantRateSeek?
    private var estimatedStride: Double?
    private var firstRead: Data?
    private var decoder: GrowingMP3Decoder?
    private var byte = 0
    private var decodedFrame = 0
    private var target = 0

    init(download: ProgressiveMP3Download) {
        self.download = download
    }

    var sourceChannels: Int { index?.channels ?? 2 }

    func start(at frame: Int) async throws {
        try Task.checkCancellation()
        if index == nil {
            let head = try await download.read(at: 0)
            let offset = try MP3PacketIndex.tagLength(head.data)
            guard offset < head.length else { throw PauseShorteningError.noAudio }
            let prefix = offset == 0 ? head.data : try await download.read(at: offset).data
            let layout = try MP3StreamLayout(prefix)
            let index = try MP3PacketIndex(start: offset + layout.skip, prefix: prefix.dropFirst(layout.skip))
            guard layout.valid == nil || index.scale == 1 else { throw PauseShorteningError.noAudio }
            self.layout = layout
            self.index = index
            indexedThrough = index.start
            length = head.length
            if download.isStreaming, offset > 0 {
                download.readBufferedChapters(audioOffset: offset)
            }
            // A stale packet table can disagree with EOF. Use its length only for presentation.
            if download.isStreaming, let frames = layout.valid {
                download.reportDurationEstimate(PauseShorteningFormat.seconds(frames))
            }
        }
        try Task.checkCancellation()
        guard let index, let layout, frame >= 0, frame < (layout.valid ?? Int.max / 4) else {
            throw PauseShorteningError.noAudio
        }
        if download.isStreaming {
            try await startStream(at: frame, index: index, layout: layout)
            return
        }
        // Give a skip just ahead of the writer one shared deadline across all reads.
        let limit = indexedThrough + 2 * 1024 * 1024
        let deadline = ContinuousClock.now + .seconds(1)
        while !index.covers(frame: frame, priming: layout.priming) {
            guard index.indexing, indexedThrough + 4096 <= limit else { throw PauseShorteningError.noAudio }
            if indexedThrough + 4096 > download.readableByteCount,
               !index.covers(frame: max(0, frame - 5 * PauseShorteningFormat.framesPerSecond), priming: layout.priming) {
                throw PauseShorteningError.noAudio
            }
            let data = try await download.read(at: indexedThrough, until: deadline).data
            guard !data.isEmpty else { throw PauseShorteningError.noAudio }
            index.index(data, at: indexedThrough)
            indexedThrough += data.count
        }
        let anchor = try index.anchor(for: frame, priming: layout.priming)
        decoder = try GrowingMP3Decoder()
        decodedFrame = anchor.frame
        byte = anchor.byte
        target = frame
    }

    private func startStream(at frame: Int, index: MP3PacketIndex, layout: MP3StreamLayout) async throws {
        let limit = indexedThrough + 1_572_864
        while !index.covers(frame: frame, priming: layout.priming), index.count < MP3PacketIndex.strideSample {
            try await extendIndex(index)
        }
        if !index.covers(frame: frame, priming: layout.priming),
           index.covers(frame: max(0, frame - 45 * PauseShorteningFormat.framesPerSecond), priming: layout.priming),
           !shouldJump(frame: frame, index: index, layout: layout) {
            var deadline = ContinuousClock.now + .seconds(4)
            while !index.covers(frame: frame, priming: layout.priming) {
                guard indexedThrough + 4096 <= limit else { throw PauseShorteningError.noAudio }
                try await extendIndex(index, until: deadline)
                // A pause can suspend a successful read past its original deadline.
                if ContinuousClock.now >= deadline { deadline = .now + .seconds(4) }
            }
        }
        if index.covers(frame: frame, priming: layout.priming) {
            let anchor = try index.anchor(for: frame, priming: layout.priming)
            decodedFrame = anchor.frame
            byte = anchor.byte
            firstRead = nil
        } else {
            // A Xing TOC quantizes a byte offset to 1/256 of the file, not a packet boundary.
            guard download.supportsRandomAccess, layout.allowsConstantRateSeek,
                  let stride = index.constantStride, length >= 4096 else {
                throw PauseShorteningError.noAudio
            }
            if seekTable == nil {
                let trailer = try await download.read(at: length - 4096).data
                try Task.checkCancellation()
                seekTable = try MP3ConstantRateSeek(
                    index: index, layout: layout, stride: stride, length: length, trailer: trailer
                )
            }
            guard let seekTable else { throw PauseShorteningError.noAudio }
            let anchor = try await seekTable.anchor(for: frame, priming: layout.priming, download: download)
            decodedFrame = anchor.frame
            byte = anchor.byte
            firstRead = anchor.data
        }
        decoder = try GrowingMP3Decoder()
        target = frame
    }

    private func extendIndex(_ index: MP3PacketIndex, until deadline: ContinuousClock.Instant? = nil) async throws {
        guard index.indexing else { throw PauseShorteningError.noAudio }
        let bytes = try await download.read(at: indexedThrough, until: deadline).data
        try Task.checkCancellation()
        guard !bytes.isEmpty else { throw PauseShorteningError.audioEndedEarly }
        advanceIndex(bytes, index: index)
    }

    private func shouldJump(frame: Int, index: MP3PacketIndex, layout: MP3StreamLayout) -> Bool {
        guard download.supportsRandomAccess, layout.allowsConstantRateSeek,
              let stride = index.constantStride, let packets = index.estimatedPacketCount(length: length) else {
            return false
        }
        if let valid = layout.valid, valid + layout.priming + layout.remainder != packets * index.first.samples {
            return false
        }
        let targetPacket = (frame / index.scale + layout.priming) / index.first.samples
        let buffered = download.streamBufferedRange
        let targetEnd = index.start + Int(Double(targetPacket + 1) * stride)
        return !buffered.contains(indexedThrough) || targetEnd > buffered.upperBound
    }

    private func advanceIndex(_ data: Data, index: MP3PacketIndex) {
        let sampling = index.count < MP3PacketIndex.strideSample
        index.index(data, at: indexedThrough)
        indexedThrough += data.count
        guard download.isStreaming, layout?.valid == nil, layout?.allowsConstantRateSeek == true else { return }
        // A uniform introduction can hide a variable-rate episode. Once the
        // prefix prediction fails, use the feed duration for the rest of playback.
        if let estimatedStride, index.constantStride != estimatedStride {
            self.estimatedStride = nil
            seekTable = nil
            download.reportDurationEstimate(nil)
        }
        guard sampling, let stride = index.constantStride, let count = index.estimatedPacketCount(length: length) else {
            return
        }
        estimatedStride = stride
        download.reportDurationEstimate(Double(count * index.first.samples) / Double(index.first.rate))
    }

    func next(_ receive: (UnsafeBufferPointer<Float>) -> Void) async throws -> Bool {
        guard let decoder, let index else { return false }
        let data: Data
        if let firstRead {
            data = firstRead
            self.firstRead = nil
        } else {
            data = try await download.read(at: byte).data
        }
        try Task.checkCancellation()
        // A backward seek may cross the old index frontier in the middle of a read.
        if byte <= indexedThrough, byte + data.count > indexedThrough {
            advanceIndex(data.dropFirst(indexedThrough - byte), index: index)
        }
        byte += data.count
        try decoder.decode(data) { samples in
            let end = decodedFrame + samples.count / 2
            let first = max(target, decodedFrame)
            let last = min(end, layout?.valid ?? end)
            if first < last {
                let range = ((first - decodedFrame) * 2) ..< ((last - decodedFrame) * 2)
                receive(UnsafeBufferPointer(rebasing: samples[range]))
            }
            decodedFrame = end
        }
        try Task.checkCancellation()
        if let layout, let valid = layout.valid, decodedFrame > valid + layout.remainder {
            throw PauseShorteningError.noAudio
        }
        if data.isEmpty {
            self.decoder = nil
            guard decodedFrame > target, decodedFrame >= (layout?.valid ?? 0) else {
                throw PauseShorteningError.audioEndedEarly
            }
        }
        return true
    }
}
