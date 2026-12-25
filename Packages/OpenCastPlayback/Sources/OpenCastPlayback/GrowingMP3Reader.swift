import Foundation

nonisolated final class GrowingMP3Reader {
    private let download: ProgressiveMP3Download
    private var index: MP3PacketIndex?
    private var layout: MP3StreamLayout?
    private var indexedThrough = 0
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
        }
        try Task.checkCancellation()
        guard let index, let layout, frame >= 0, frame < (layout.valid ?? Int.max / 4) else {
            throw PauseShorteningError.noAudio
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

    func next(_ receive: (UnsafeBufferPointer<Float>) -> Void) async throws -> Bool {
        guard let decoder, let index else { return false }
        let data = try await download.read(at: byte).data
        try Task.checkCancellation()
        // A backward seek may cross the old index frontier in the middle of a read.
        if byte <= indexedThrough, byte + data.count > indexedThrough {
            index.index(data.dropFirst(indexedThrough - byte), at: indexedThrough)
            indexedThrough = byte + data.count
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
