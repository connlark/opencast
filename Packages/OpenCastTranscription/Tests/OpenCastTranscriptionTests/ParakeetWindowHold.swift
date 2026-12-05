import Synchronization

final class ParakeetWindowHold: Sendable {
    let started: AsyncStream<Int>
    let ended: AsyncStream<Int>
    private let startedContinuation: AsyncStream<Int>.Continuation
    private let endedContinuation: AsyncStream<Int>.Continuation
    private let outcomes: [AsyncStream<Result<Void, any Error>>]
    private let outcomeContinuations: [AsyncStream<Result<Void, any Error>>.Continuation]
    private let decoding = Mutex<Set<Int>>([])

    init(windowCount: Int) {
        let started = AsyncStream.makeStream(of: Int.self)
        let ended = AsyncStream.makeStream(of: Int.self)
        let outcomes = (0..<windowCount).map { _ in AsyncStream.makeStream(of: Result<Void, any Error>.self) }
        self.started = started.stream
        startedContinuation = started.continuation
        self.ended = ended.stream
        endedContinuation = ended.continuation
        self.outcomes = outcomes.map(\.stream)
        outcomeContinuations = outcomes.map(\.continuation)
    }

    var windowsDecoding: Set<Int> {
        decoding.withLock { $0 }
    }

    func finish(_ window: Int) {
        outcomeContinuations[window].yield(.success(()))
    }

    func fail(_ window: Int, with error: any Error) {
        outcomeContinuations[window].yield(.failure(error))
    }

    func wait(for window: Int) async throws {
        decoding.withLock { _ = $0.insert(window) }
        startedContinuation.yield(window)
        defer {
            decoding.withLock { _ = $0.remove(window) }
            endedContinuation.yield(window)
        }
        for await outcome in outcomes[window] {
            return try outcome.get()
        }
        throw CancellationError()
    }
}
