import Foundation
import OpenCastCore
import Synchronization

/// Payload counts exclude TCP/TLS overhead, URLSession's own buffers and the decoded PCM queue.
public nonisolated struct MP3StreamMetrics: Sendable {
    public fileprivate(set) var receivedBytes = 0
    public fileprivate(set) var peakBufferedBytes = 0
    public fileprivate(set) var bufferedBytes = 0
    public fileprivate(set) var requestCount = 0
    public fileprivate(set) var invalidated = false
    fileprivate var waits = 0
}

/// A single decoder drives a single outstanding range. Only decoder demand can start
/// a new request. Network callbacks can fill the current window but never advance it.
nonisolated final class MP3RangeStream: NSObject, URLSessionDataDelegate {
    private static let requestSize = 256 * 1024
    private static let history = 128 * 1024
    private static let lowWater = 48 * 1024
    private static let overlap = 1024

    private nonisolated struct State {
        var metrics = MP3StreamMetrics()
        var bytes = Data()
        var base = 0
        var end: Int { base + bytes.count }
        var length: Int?
        var url: URL
        var validator: String?
        var paused = false
        var task: URLSessionDataTask?
        var requested = 0 ..< 0
        var cursor = 0
        var responseEnd = 0
        var initialEnd = 0
        var retries = 0
        var retryAfter: ContinuousClock.Instant?
        var retryTask: Task<Void, Never>?
        var waiter: AsyncStream<Void>.Continuation?
        var threshold = 0

        mutating func signal() {
            waiter?.finish()
            waiter = nil
            retryTask?.cancel()
            retryTask = nil
        }

        mutating func stop() {
            task?.cancel()
            task = nil
            signal()
        }

        mutating func fail() {
            metrics.invalidated = true
            stop()
            bytes = Data()
            metrics.bufferedBytes = 0
        }
    }

    private let state: Mutex<State>
    private let session: URLSession

    init(url: URL) {
        state = Mutex(State(url: url))
        let configuration = OpenCastURLSessionFactory.streamingRangeConfiguration()
        configuration.timeoutIntervalForRequest = 12
        session = URLSession(configuration: configuration)
    }

    var metrics: MP3StreamMetrics { state.withLock { $0.metrics } }
    var supportsRandomAccess: Bool { state.withLock { $0.validator != nil } }
    var bufferedRange: Range<Int> { state.withLock { $0.base ..< $0.end } }
    var waitCount: Int { state.withLock { $0.metrics.waits } }

    func chapterPrefix(audioOffset: Int) -> Data? {
        state.withLock { state in
            guard state.base == 0, audioOffset > 0, audioOffset < state.bytes.count,
                  state.bytes.range(of: Data("CHAP".utf8), in: 0..<audioOffset) != nil else { return nil }
            return state.bytes.subdata(in: 0..<min(audioOffset + 4096, state.bytes.count))
        }
    }

    func invalidate() {
        state.withLock { $0.fail() }
        session.invalidateAndCancel()
    }

    func pause(_ paused: Bool) {
        state.withLock { state in
            guard state.paused != paused else { return }
            state.paused = paused
            state.stop()
            state.retries = 0
            state.retryAfter = nil
        }
    }

    private enum Step {
        case ready(Data, Int)
        case wait(AsyncStream<Void>, paused: Bool)
    }

    func read(at offset: Int, until deadline: ContinuousClock.Instant?) async throws -> (Data, Int) {
        // A forward scan shares a short deadline. Ordinary refills allow a 46-second
        // outage plus a timeout and backoff. A user pause never spends this budget.
        var limitTime = deadline ?? .now + .seconds(75)
        while true {
            try Task.checkCancellation()
            let step: Step = try state.withLock { state in
                guard !state.metrics.invalidated, offset >= 0, offset <= (state.length ?? 0),
                      state.waiter == nil else { throw PauseShorteningError.audioEndedEarly }
                if let length = state.length, offset == length { return .ready(Data(), length) }
                let limit = min(offset + 4096, state.length ?? Int.max)
                if !state.paused {
                    guard ContinuousClock.now < limitTime else { throw URLError(.timedOut) }
                    let inWindow = offset >= state.base && offset <= state.end
                    let pending = state.task != nil && offset >= state.end && offset < state.requested.upperBound
                    if !inWindow && !pending {
                        // Random access must not splice together two unidentifiable encodes.
                        guard state.validator != nil || state.length == nil else {
                            throw PauseShorteningError.noAudio
                        }
                        state.stop()
                        state.bytes = Data()
                        state.base = offset
                        state.metrics.bufferedBytes = 0
                        state.retries = 0
                        state.retryAfter = nil
                    }
                    if state.task == nil, state.end < (state.length ?? Int.max),
                       state.end - offset < Self.lowWater,
                       state.retryAfter == nil || state.retryAfter! <= .now {
                        try request(&state, demand: offset)
                    }
                    if let length = state.length, offset >= state.base, limit <= state.end {
                        let first = offset - state.base
                        return .ready(state.bytes.subdata(in: first ..< first + limit - offset), length)
                    }
                }
                let (stream, waiter) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                state.metrics.waits += 1
                state.threshold = limit
                state.waiter = waiter
                if !state.paused {
                    let retry = min(limitTime, state.retryAfter ?? limitTime)
                    state.retryTask = Task {
                        try? await Task.sleep(until: retry, clock: .continuous)
                        waiter.finish()
                    }
                }
                return .wait(stream, paused: state.paused)
            }
            switch step {
            case let .ready(bytes, length):
                return (bytes, length)
            case let .wait(stream, paused):
                for await _ in stream {}
                state.withLock { $0.signal() }
                if paused { limitTime = .now + .seconds(deadline == nil ? 75 : 4) }
            }
        }
    }

    private func request(_ state: inout State, demand: Int) throws {
        guard state.retries < 13 else { throw URLError(.networkConnectionLost) }
        let offset = state.end
        // Compact only at a range boundary. A backward seek retains its reservoir preroll.
        let drop = max(0, state.bytes.count - Self.history)
        if drop > 0 {
            state.bytes = state.bytes.subdata(in: drop ..< state.bytes.count)
            state.base += drop
        }
        guard demand >= state.base else { throw PauseShorteningError.noAudio }
        let overlap = state.validator == nil ? min(Self.overlap, state.bytes.count) : 0
        let start = offset - overlap
        let end = min(start + Self.requestSize, state.length ?? Int.max)
        var request = URLRequest(url: state.url)
        request.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(state.validator, forHTTPHeaderField: "If-Range")
        let task = session.dataTask(with: request)
        task.delegate = self
        state.retryAfter = nil
        state.task = task
        state.initialEnd = offset
        state.requested = start ..< end
        state.cursor = start
        state.responseEnd = 0
        state.metrics.bufferedBytes = state.bytes.count
        state.metrics.requestCount += 1
        task.resume()
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let accepted = state.withLock { state in
            guard state.task === dataTask, let http = response as? HTTPURLResponse else { return false }
            if http.statusCode == 408 || http.statusCode == 429 || (500 ... 599).contains(http.statusCode) {
                return false
            }
            guard let url = http.url,
                  let length = Self.validatedLength(http, requested: state.requested),
                  state.length == nil || (state.length == length && state.validator == Self.validator(http) && state.url == url)
            else {
                state.fail()
                return false
            }
            state.url = url
            state.validator = Self.validator(http)
            state.length = length
            state.responseEnd = min(length, state.requested.upperBound)
            return true
        }
        completionHandler(accepted ? .allow : .cancel)
    }

    private static func validator(_ http: HTTPURLResponse) -> String? {
        if let tag = http.value(forHTTPHeaderField: "ETag"), tag.hasPrefix("\""), tag.hasSuffix("\"") {
            return tag
        }
        return http.value(forHTTPHeaderField: "Last-Modified")
    }

    static func validatedLength(_ http: HTTPURLResponse, requested: Range<Int>) -> Int? {
        guard http.statusCode == 206,
              (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
              let value = http.value(forHTTPHeaderField: "Content-Range")?.lowercased(),
              let slash = value.firstIndex(of: "/"),
              let total = Int(value[value.index(after: slash)...]), (1 ... Int(Int32.max)).contains(total),
              requested.lowerBound < total else { return nil }
        let end = min(total, requested.upperBound)
        guard value[..<slash] == "bytes \(requested.lowerBound)-\(end - 1)",
              http.expectedContentLength == -1 || http.expectedContentLength == end - requested.lowerBound
        else { return nil }
        return total
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        state.withLock { state in
            guard state.task === dataTask else { return }
            state.metrics.receivedBytes += data.count
            guard data.count <= state.responseEnd - state.cursor else {
                state.fail()
                return
            }
            // With no validator a sequential refill must repeat the preceding bytes exactly.
            let count = min(state.end - state.cursor, data.count)
            if count > 0 {
                let start = state.cursor - state.base
                guard data.prefix(count).elementsEqual(state.bytes[start ..< start + count]) else {
                    state.fail()
                    return
                }
            }
            state.cursor += data.count
            state.bytes.append(data.dropFirst(count))
            state.metrics.bufferedBytes = state.bytes.count
            state.metrics.peakBufferedBytes = max(state.metrics.peakBufferedBytes, state.bytes.count)
            if state.end >= state.threshold { state.signal() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        state.withLock { state in
            guard state.task === task else { return }
            state.task = nil
            if state.responseEnd > 0 && state.cursor == state.responseEnd {
                state.retries = 0
            } else {
                // Overlap bytes do not refill the decoder. Only a new block resets backoff.
                state.retries = state.end - state.initialEnd >= 4096 ? 1 : state.retries + 1
                let delay = min(8_000, 250 << min(state.retries - 1, 5))
                state.retryAfter = .now + .milliseconds(delay)
            }
            state.signal()
        }
    }
}
