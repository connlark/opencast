import CoreML

struct ParakeetAudioWindow {
    var index: Int
    /// 16 kHz mono Float32, zero-padded to the model's window.
    var samples: MLMultiArray
    var sampleCount: Int
}
