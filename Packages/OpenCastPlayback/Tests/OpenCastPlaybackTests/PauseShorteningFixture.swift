@preconcurrency import AVFoundation
import Foundation

/// A pause of one second gives up 35,986 frames, 0.816 s.
enum PauseShorteningFixture {
    enum Section {
        case tone(seconds: Double, amplitude: Float = 0.05)
        case silence(seconds: Double)
    }

    static func pauses(_ count: Int) -> [Section] {
        [.tone(seconds: 1)] + Array(repeating: [.silence(seconds: 1), .tone(seconds: 1)], count: count).flatMap(\.self)
    }

    /// At another sample rate the sections last longer or shorter in proportion.
    static func writeWave(
        _ sections: [Section], channels: AVAudioChannelCount = 2, sampleRate: Double = 44_100
    ) throws -> URL {
        let samples = sections.flatMap { section in
            switch section {
            case .tone(let seconds, let amplitude): tone(seconds: seconds, amplitude: amplitude)
            case .silence(let seconds): [Float](repeating: 0, count: Int(seconds * 44_100))
            }
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<Int(channels) {
            buffer.floatChannelData![channel].update(from: samples, count: samples.count)
        }
        let url = temporaryURL(fileExtension: "wav")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    /// Starts at its peak, so its first sample is not silent.
    static func tone(seconds: Double, amplitude: Float = 0.05) -> [Float] {
        (0..<Int(seconds * 44_100)).map { amplitude * Float(cos(2 * Double.pi * 440 * Double($0) / 44_100)) }
    }

    /// Ten seconds of silent frames under a header that promises 52.
    static func writeMP3EndingEarly() throws -> URL {
        let header: [UInt8] = [0xFF, 0xFB, 0x90, 0x00]
        let info = [UInt8](repeating: 0, count: 32) + Array("Xing".utf8) + [0, 0, 0, 1, 0, 0, 0x07, 0xD0]
        let frame = header + [UInt8](repeating: 0, count: 413)
        let bytes = header + info + [UInt8](repeating: 0, count: 413 - info.count)
            + Array(repeating: frame, count: 400).flatMap(\.self)
        return try write(Data(bytes), fileExtension: "mp3")
    }

    static func writeAACDamagedInTheMiddle() throws -> URL {
        let url = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a", settings: VoiceBoostAudioFixture.aacSettings(), duration: 20
        )
        defer { try? FileManager.default.removeItem(at: url) }
        var data = try Data(contentsOf: url)
        let middle = data.count / 2
        data.replaceSubrange(middle..<(middle + 4_000), with: Data(repeating: 0xA5, count: 4_000))
        return try write(data, fileExtension: "m4a")
    }

    /// Its last AAC packets reach past its duration, and the decoder returns them whole.
    static func writeMovieWithAudioPastItsDuration() async throws -> URL {
        let source = try VoiceBoostAudioFixture.writeSine(
            fileExtension: "m4a", settings: VoiceBoostAudioFixture.aacSettings(), duration: 8
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        let url = temporaryURL(fileExtension: "mov")
        let movie = try AVMutableMovie(settingsFrom: nil, options: nil)
        movie.defaultMediaDataStorage = AVMediaDataStorage(url: url)
        try movie.addMutableTrack(withMediaType: .audio, copySettingsFrom: track, options: nil)!.insertTimeRange(
            CMTimeRange(start: .zero, duration: CMTime(value: 220_500, timescale: 44_100)),
            of: track, at: .zero, copySampleData: true
        )
        try movie.writeHeader(to: url, fileType: .mov, options: [])
        return url
    }

    static func writeMovieWithoutTracks() throws -> URL {
        let url = temporaryURL(fileExtension: "mov")
        try AVMutableMovie(settingsFrom: nil, options: nil).writeHeader(to: url, fileType: .mov, options: [])
        return url
    }

    static func write(_ data: Data, fileExtension: String) throws -> URL {
        let url = temporaryURL(fileExtension: fileExtension)
        try data.write(to: url)
        return url
    }

    private static func temporaryURL(fileExtension: String) -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "opencast-pause-shortening-\(UUID().uuidString).\(fileExtension)")
    }
}
