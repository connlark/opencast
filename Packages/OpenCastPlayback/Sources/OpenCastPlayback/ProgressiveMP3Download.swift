import Darwin
import Foundation
import OpenCastCore
import Synchronization

public nonisolated final class ProgressiveMP3Download: Sendable {
    private nonisolated struct State {
        var stream: MP3RangeStream?
        var durationEstimate: Double?
        var paused = false
        var file: FileHandle?
        var length = 0
        var committed = 0
        var identity: PlaybackLocalFileIdentity?
        var invalidated = false
        var waiter: AsyncStream<Void>.Continuation?
        var threshold = 0
        var waits = 0

        mutating func wake() {
            waiter?.finish()
            waiter = nil
        }

        mutating func fail() {
            invalidated = true
            durationEstimate = nil
            file = nil
            wake()
        }
    }

    public static let recoveryTimeout = Duration.seconds(OpenCastURLSessionFactory.downloadRequestTimeout * 2)

    /// Installed by the owner of a temporary transfer only after it has been admitted.
    /// Reader invalidation alone (a seek, user action or episode change) must not cancel a download.
    @MainActor public var onStartupTimeout: (@MainActor (ProgressiveMP3Download) -> Void)?

    @MainActor var onChapters: (([EpisodeChapter]) -> Void)?

    func readBufferedChapters(audioOffset: Int) {
        guard let stream = state.withLock({ $0.stream }),
              let prefix = stream.chapterPrefix(audioOffset: audioOffset) else { return }
        Task { @MainActor [weak self] in
            guard self?.onChapters != nil,
                  let chapters = try? await AVAssetChapterReader.chapters(inMP3Prefix: prefix),
                  !chapters.isEmpty else { return }
            self?.onChapters?(chapters)
        }
    }

    public let sourceURL: URL
    public let isStreaming: Bool
    private let state = Mutex(State())

    public convenience init(sourceURL: URL) {
        self.init(sourceURL: sourceURL, streaming: false)
    }

    public static func streaming(sourceURL: URL) -> ProgressiveMP3Download {
        ProgressiveMP3Download(sourceURL: sourceURL, streaming: true)
    }

    private init(sourceURL: URL, streaming: Bool) {
        self.sourceURL = sourceURL
        isStreaming = streaming
    }

    deinit {
        state.withLock { $0.stream }?.invalidate()
    }

    public var streamMetrics: MP3StreamMetrics {
        state.withLock { $0.stream }?.metrics ?? MP3StreamMetrics()
    }

    func setStreamingPaused(_ paused: Bool) {
        guard isStreaming else { return }
        state.withLock {
            $0.paused = paused
            $0.stream?.pause(paused)
        }
    }

    public var isInvalidated: Bool {
        state.withLock { $0.invalidated || $0.stream?.metrics.invalidated == true }
    }

    var supportsRandomAccess: Bool { state.withLock { $0.stream?.supportsRandomAccess == true } }
    var streamBufferedRange: Range<Int> { state.withLock { $0.stream?.bufferedRange ?? 0 ..< 0 } }
    var durationEstimate: Double? { state.withLock { $0.durationEstimate } }

    func reportDurationEstimate(_ seconds: Double?) {
        if let seconds, !seconds.isFinite || seconds <= 0 { return }
        state.withLock {
            guard !$0.invalidated else { return }
            $0.durationEstimate = seconds
        }
    }

    var readWaitCount: Int {
        state.withLock { $0.stream?.waitCount ?? $0.waits }
    }

    var readableByteCount: Int {
        state.withLock { $0.stream?.metrics.receivedBytes ?? $0.committed }
    }

    var completedIdentity: PlaybackLocalFileIdentity? {
        state.withLock { $0.identity }
    }

    public func invalidate() {
        state.withLock {
            if $0.identity == nil, !$0.invalidated {
                $0.stream?.invalidate()
                $0.fail()
            }
        }
    }

    // A progress value is readable only after the corresponding write. Keep the
    // descriptor across the move so a replacement at either path cannot splice in.
    public func publish(file url: URL, through offset: Int64, expected: Int64?) {
        state.withLock { state in
            guard !state.invalidated, state.identity == nil else { return }
            guard url.isFileURL, let expected, (1 ... 268_435_456).contains(expected),
                  state.length == 0 || state.length == expected,
                  offset >= state.committed, offset <= expected else {
                state.fail()
                return
            }
            if state.file == nil {
                state.file = try? FileHandle(forReadingFrom: url)
            }
            var info = stat()
            guard let file = state.file, fstat(file.fileDescriptor, &info) == 0,
                  offset <= info.st_size, info.st_size <= expected else {
                state.fail()
                return
            }
            state.length = Int(expected)
            state.committed = Int(offset)
            if state.committed >= state.threshold {
                state.wake()
            }
        }
    }

    public func resumePoint(at url: URL, writer: FileHandle? = nil) -> (offset: Int64, length: Int64)? {
        state.withLock { state in
            guard !state.invalidated, state.identity == nil, let file = state.file,
                  let identity = PlaybackLocalFileIdentity(at: url) else { return nil }
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, identity.fileNumber == info.st_ino,
                  identity.byteCount == info.st_size, info.st_size >= state.committed,
                  info.st_size > 0, info.st_size < state.length else { return nil }
            if let writer {
                var other = stat()
                guard fstat(writer.fileDescriptor, &other) == 0,
                      other.st_ino == info.st_ino, other.st_dev == info.st_dev else { return nil }
            }
            return (info.st_size, Int64(state.length))
        }
    }

    public func complete(at url: URL, bytes: Int64) {
        state.withLock { state in
            guard !state.invalidated, state.identity == nil else { return }
            var info = stat()
            guard let file = state.file, state.length == bytes,
                  fstat(file.fileDescriptor, &info) == 0, info.st_size == bytes,
                  let identity = PlaybackLocalFileIdentity(at: url),
                  identity.fileNumber == info.st_ino, identity.byteCount == bytes else {
                state.fail()
                return
            }
            state.identity = identity
            state.committed = state.length
            state.wake()
        }
    }

    func read(at offset: Int, until deadline: ContinuousClock.Instant? = nil) async throws -> (data: Data, length: Int) {
        if isStreaming {
            let stream = try state.withLock { state in
                guard !state.invalidated else { throw PauseShorteningError.audioEndedEarly }
                if let stream = state.stream { return stream }
                let stream = MP3RangeStream(url: sourceURL)
                stream.pause(state.paused)
                state.stream = stream
                return stream
            }
            return try await stream.read(at: offset, until: deadline)
        }
        // One feed owns the reader. Even the final prefix cannot signal clean EOF
        // until the downloader has verified and promoted this file generation.
        let wake: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)? = try state.withLock { state in
            guard !state.invalidated, offset >= 0,
                  state.length == 0 || offset <= state.length else {
                throw PauseShorteningError.audioEndedEarly
            }
            let end = offset + 4096
            if state.identity != nil || end <= state.committed {
                return nil
            }
            guard state.waiter == nil else { throw PauseShorteningError.audioEndedEarly }
            let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            state.waits += 1
            state.waiter = signal.continuation
            state.threshold = end
            return signal
        }
        if let wake {
            let timeout = Task {
                // Allow the downloader to retry once after a request timeout.
                let limit = deadline ?? .now + Self.recoveryTimeout
                try await Task.sleep(until: limit, clock: .continuous)
                wake.continuation.finish()
            }
            defer { timeout.cancel() }
            for await _ in wake.stream {}
            state.withLock { $0.wake() }
        }
        try Task.checkCancellation()
        let (file, length) = try state.withLock { state in
            guard !state.invalidated, let file = state.file,
                  state.identity != nil || state.committed >= offset + 4096 else {
                throw PauseShorteningError.audioEndedEarly
            }
            return (file, state.length)
        }
        let count = min(4096, length - offset)
        var data = Data(count: count)
        if count > 0 {
            try data.withUnsafeMutableBytes { bytes in
                var read = 0
                while read < count {
                    let n = pread(file.fileDescriptor, bytes.baseAddress! + read, count - read, off_t(offset + read))
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { throw PauseShorteningError.audioEndedEarly }
                    read += n
                }
            }
        }
        guard !isInvalidated else { throw PauseShorteningError.audioEndedEarly }
        return (data, length)
    }
}
