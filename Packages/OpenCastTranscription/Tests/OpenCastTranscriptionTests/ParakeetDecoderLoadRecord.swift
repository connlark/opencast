import Synchronization

final class ParakeetDecoderLoadRecord: Sendable {
    let heldLoadStarted: AsyncStream<Void>
    private let heldLoadStartedContinuation: AsyncStream<Void>.Continuation
    private let release: AsyncStream<Void>
    private let releaseContinuation: AsyncStream<Void>.Continuation
    private let heldName: String?
    private let names = Mutex<[String]>([])

    init(heldName: String? = nil) {
        let heldLoadStarted = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        self.heldLoadStarted = heldLoadStarted.stream
        heldLoadStartedContinuation = heldLoadStarted.continuation
        self.release = release.stream
        releaseContinuation = release.continuation
        self.heldName = heldName
    }

    var started: [String] {
        names.withLock { $0 }
    }

    func releaseHeldLoad() {
        releaseContinuation.yield()
    }

    func load(_ name: String) async {
        names.withLock { $0.append(name) }
        guard name == heldName else {
            return
        }
        heldLoadStartedContinuation.yield()
        for await _ in release {
            return
        }
    }
}
