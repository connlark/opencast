import CoreML
import Foundation

final class CoreMLParakeetWindowDecoder: ParakeetWindowDecoding {
    private static let frameSeconds = 0.08
    private static let maximumEmissionsPerFrame = 10
    private static let vocabularyFileName = "parakeet_vocab.json"

    private let windowSampleCount: Int
    private let blankTokenID: Int
    // Only the asynchronous prediction is made on these: Core ML makes it safe from several tasks at
    // once on one model, and the synchronous one is not.
    private nonisolated(unsafe) let preprocessor: MLModel
    private nonisolated(unsafe) let encoder: MLModel
    private nonisolated(unsafe) let decoder: MLModel
    private nonisolated(unsafe) let joint: MLModel
    private let encoderStep: [Int]
    private let hiddenState: [Int]
    private let cellState: [Int]
    private let vocabulary: [Int: String]

    init(
        model: OpenCastParakeetModel,
        location: OpenCastWhisperModelLocation,
        computeUnits: MLComputeUnits
    ) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        func load(_ name: String, inputs: [String], outputs: [String]) throws -> MLModel {
            let url = location.modelFolder.appending(path: "\(name).mlmodelc")
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ParakeetTranscriptionError.modelMismatch("\(name).mlmodelc is missing")
            }
            try Task.checkCancellation()
            let loaded = try MLModel(contentsOf: url, configuration: configuration)
            let description = loaded.modelDescription
            if let input = inputs.first(where: { description.inputDescriptionsByName[$0] == nil }) {
                throw ParakeetTranscriptionError.modelMismatch("\(name) has no input \(input)")
            }
            if let output = outputs.first(where: { description.outputDescriptionsByName[$0] == nil }) {
                throw ParakeetTranscriptionError.modelMismatch("\(name) has no output \(output)")
            }
            return loaded
        }

        windowSampleCount = model.windowSampleCount
        blankTokenID = model.blankTokenID
        preprocessor = try load("Preprocessor", inputs: ["audio_signal", "audio_length"], outputs: ["mel", "mel_length"])
        encoder = try load("Encoder", inputs: ["mel", "mel_length"], outputs: ["encoder", "encoder_length"])
        decoder = try load(
            "Decoder",
            inputs: ["targets", "target_length", "h_in", "c_in"],
            outputs: ["decoder", "h_out", "c_out"]
        )
        joint = try load(model.jointName, inputs: ["encoder_step", "decoder_step"], outputs: ["token_id", "duration"])
        encoderStep = try Self.inputShape(joint, "encoder_step")
        hiddenState = try Self.inputShape(decoder, "h_in")
        cellState = try Self.inputShape(decoder, "c_in")
        vocabulary = try Self.vocabulary(at: location.tokenizerFolder.appending(path: Self.vocabularyFileName))
    }

    @concurrent func tokens(in window: ParakeetAudioWindow) async throws -> [ParakeetToken] {
        let signal = try Self.tensor([1, windowSampleCount])
        signal.withUnsafeMutableBytes { signalBytes, _ in
            window.samples.withUnsafeBytes { sampleBytes in
                signalBytes.copyMemory(from: UnsafeRawBufferPointer(
                    rebasing: sampleBytes.prefix(window.sampleCount * MemoryLayout<Float>.stride)
                ))
            }
        }
        let features = try await predict(preprocessor, [
            "audio_signal": signal,
            "audio_length": Self.integer(window.sampleCount)
        ])
        let encoding = try await predict(encoder, [
            "mel": features.parakeetArray("mel"),
            "mel_length": features.parakeetArray("mel_length")
        ])
        let encoded = try encoding.parakeetArray("encoder")
        guard encoded.dataType == .float32 else {
            throw ParakeetTranscriptionError.modelMismatch("Encoder output is not Float32")
        }
        guard encoded.shape.count == 3 else {
            throw ParakeetTranscriptionError.modelMismatch("Encoder output has \(encoded.shape.count) dimensions, not 3")
        }
        let frameCount = min(try encoding.parakeetArray("encoder_length")[0].intValue, encoded.shape[2].intValue)
        let acoustic = try Self.tensor(encoderStep)
        let channelStride = encoded.strides[1].intValue
        let timeStride = encoded.strides[2].intValue
        let targetLength = try Self.integer(1)
        var predictor = try await predict(decoder, [
            "targets": Self.integer(blankTokenID, shape: [1, 1]),
            "target_length": targetLength,
            "h_in": Self.tensor(hiddenState),
            "c_in": Self.tensor(cellState)
        ])
        let seconds = Double(window.sampleCount) / Double(ParakeetTranscriptionService.sampleRate)
        var frame = 0
        var emissions = 0
        var tokens: [ParakeetToken] = []
        while frame < frameCount {
            try Task.checkCancellation()
            encoded.withUnsafeBufferPointer(ofType: Float.self) { encodedValues in
                acoustic.withUnsafeMutableBufferPointer(ofType: Float.self) { frameValues, frameStrides in
                    for channel in 0..<encoderStep[1] {
                        frameValues[channel * frameStrides[1]] = encodedValues[channel * channelStride + frame * timeStride]
                    }
                }
            }
            let decision = try await predict(joint, [
                "encoder_step": acoustic,
                "decoder_step": predictor.parakeetArray("decoder")
            ])
            let id = try decision.parakeetArray("token_id")[0].intValue
            var advance = try decision.parakeetArray("duration")[0].intValue
            if id != blankTokenID {
                guard let piece = vocabulary[id] else {
                    throw ParakeetTranscriptionError.modelMismatch("the vocabulary has no token \(id)")
                }
                tokens.append(ParakeetToken(
                    piece: piece,
                    start: min(seconds, Double(frame) * Self.frameSeconds),
                    end: min(seconds, Double(frame + max(1, advance)) * Self.frameSeconds)
                ))
                predictor = try await predict(decoder, [
                    "targets": Self.integer(id, shape: [1, 1]),
                    "target_length": targetLength,
                    "h_in": predictor.parakeetArray("h_out"),
                    "c_in": predictor.parakeetArray("c_out")
                ])
                emissions += 1
            }
            if id == blankTokenID || emissions >= Self.maximumEmissionsPerFrame {
                advance = max(1, advance)
            }
            if advance > 0 {
                frame += advance
                emissions = 0
            }
        }
        return tokens
    }

    @concurrent private func predict(_ model: MLModel, _ inputs: [String: MLMultiArray]) async throws -> MLFeatureProvider {
        try await model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs), options: MLPredictionOptions())
    }

    private static func tensor(_ shape: [Int], type: MLMultiArrayDataType = .float32) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
        array.withUnsafeMutableBytes { bytes, _ in
            _ = bytes.initializeMemory(as: UInt8.self, repeating: 0)
        }
        return array
    }

    private static func integer(_ value: Int, shape: [Int] = [1]) throws -> MLMultiArray {
        let array = try tensor(shape, type: .int32)
        array[0] = NSNumber(value: value)
        return array
    }

    private static func inputShape(_ model: MLModel, _ name: String) throws -> [Int] {
        guard let constraint = model.modelDescription.inputDescriptionsByName[name]?.multiArrayConstraint else {
            throw ParakeetTranscriptionError.modelMismatch("no array input \(name)")
        }
        return constraint.shape.map(\.intValue)
    }

    private static func vocabulary(at url: URL) throws -> [Int: String] {
        guard let data = try? Data(contentsOf: url) else {
            throw ParakeetTranscriptionError.modelMismatch("\(url.lastPathComponent) is missing")
        }
        if let pieces = try? JSONDecoder().decode([String].self, from: data) {
            return Dictionary(uniqueKeysWithValues: pieces.enumerated().map { ($0.offset, $0.element) })
        }
        guard let pieces = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw ParakeetTranscriptionError.modelMismatch("\(url.lastPathComponent) is not a vocabulary")
        }
        return try Dictionary(pieces.compactMap { key, piece in Int(key).map { ($0, piece) } }) { _, _ in
            throw ParakeetTranscriptionError.modelMismatch("\(url.lastPathComponent) gives one token two pieces")
        }
    }
}

struct CoreMLParakeetWindowDecoderLoader: ParakeetWindowDecoderLoading {
    func loadDecoder(
        model: OpenCastParakeetModel,
        location: OpenCastWhisperModelLocation,
        computeUnits: MLComputeUnits
    ) async throws -> any ParakeetWindowDecoding {
        try await Self.load(model: model, location: location, computeUnits: computeUnits)
    }

    @concurrent
    private static func load(
        model: OpenCastParakeetModel,
        location: OpenCastWhisperModelLocation,
        computeUnits: MLComputeUnits
    ) async throws -> CoreMLParakeetWindowDecoder {
        try CoreMLParakeetWindowDecoder(model: model, location: location, computeUnits: computeUnits)
    }
}

private extension MLFeatureProvider {
    func parakeetArray(_ name: String) throws -> MLMultiArray {
        guard let array = featureValue(for: name)?.multiArrayValue else {
            throw ParakeetTranscriptionError.modelMismatch("no output \(name)")
        }
        return array
    }
}
