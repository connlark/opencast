import CoreML
import Synchronization
@testable import OpenCastTranscription

final class ParakeetHeardAudio: Sendable {
    struct Window {
        var sampleCount: Int
        var samples: [Float]
    }

    private let heard = Mutex<(events: [String], windows: [Window])>(([], []))

    var events: [String] {
        heard.withLock { $0.events }
    }

    var windows: [Window] {
        heard.withLock { $0.windows }
    }

    func chunkAsked() {
        heard.withLock { $0.events.append("chunk") }
    }

    func windowGiven(_ window: ParakeetAudioWindow) {
        let samples = window.samples.withUnsafeBufferPointer(ofType: Float.self) { Array($0) }
        heard.withLock {
            $0.events.append("window \(window.index)")
            $0.windows.append(Window(sampleCount: window.sampleCount, samples: samples))
        }
    }
}
