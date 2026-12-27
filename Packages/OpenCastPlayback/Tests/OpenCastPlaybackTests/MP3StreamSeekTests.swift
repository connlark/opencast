import Foundation
import Testing
@testable import OpenCastPlayback

struct MP3StreamSeekTests {
    // Byte-exact LAME 4.1 output for 64 seconds of stereo silence at 44.1 kHz,
    // 128 kbps, reservoir disabled. Only two audio packets repeat after the Info tag.
    private func infoMP3() throws -> Data {
        let header = """
            //uQZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAASW5mbwAAAA8AAAmT
            AA+jQgADBQgKDQ8SFBcZHB4hIyYoLC4xMzY4Oz1AQkVHSkxPUVRXWlxfYWRmaWtu
            cHN1eHp9gIOFiIqNj5KUl5mcnqGjpqisrrGztri7vcDCxcfKzM/R1Nfa3N/h5Obp
            6+7w8/X4+v0AAAA5TEFNRTQuMSAAAaoAAAAAAAAAABSAJAJAbgAAgAAPo0KYRd5i
            """
        var bytes = try #require(Data(base64Encoded: header, options: .ignoreUnknownCharacters)) + Data(count: 225)
        let packet = "//uQZAAP8AAAaQAAAAgAAA0gAAABAAABpAAAACAAADSAAAAETEFNRTQuMQ=="
        let short = try #require(Data(base64Encoded: packet)) + Data(count: 374)
        var padded = short
        padded[2] |= 2
        padded.append(0)
        for i in 0 ..< 2_451 {
            let phase = i % 49
            bytes.append(phase == 0 || phase == 25 ? short : padded)
        }
        return bytes
    }

    @Test("A distant LAME Info jump excludes the tag, encoder delay and tail padding")
    func infoResume() async throws {
        let bytes = try infoMP3()
        let layout = try MP3StreamLayout(bytes.prefix(4096))
        let valid = try #require(layout.valid)
        #expect(layout.skip == 417)
        #expect(layout.priming > 0)
        #expect(valid == 64 * 44_100)
        #expect(valid + layout.priming + layout.remainder == 2_451 * 1_152)
        let server = try HTTPFixtureServer(data: bytes, fileName: "episode.mp3", contentType: "audio/mpeg")
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }
        let reader = GrowingMP3Reader(download: source)
        try await reader.start(at: 2_697_995)
        #expect(source.durationEstimate == 64)
        var remaining = 0
        while try await reader.next({ remaining += $0.count / 2 }) {}
        #expect(remaining == 124_405)
        #expect(server.recordedRequests.allSatisfy {
            guard let range = $0.byteRange?.resolved(contentLength: bytes.count) else { return false }
            return !range.overlaps(300_000 ..< 850_000)
        })
    }

    @Test("A distant stream resume reaches the exact last sample without fetching the middle")
    func distantResume() async throws {
        let bytes = Data((0..<20).flatMap { _ in PauseShorteningFixture.silentMP3Frames })
        let server = try HTTPFixtureServer(data: bytes, fileName: "episode.mp3", contentType: "audio/mpeg")
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }
        let reader = GrowingMP3Reader(download: source)
        try await reader.start(at: 9_091_595)
        var remaining = 0
        while try await reader.next({ remaining += $0.count / 2 }) {}
        #expect(remaining == 124_405)
        let requests = server.recordedRequests
        #expect(requests.allSatisfy {
            guard let range = $0.byteRange?.resolved(contentLength: bytes.count) else { return false }
            return !range.overlaps(500_000 ..< 3_000_000)
        })
    }

    @Test("A headerless CBR stream estimates its length and skips in the first response without a validator")
    func estimateAndSkip() async throws {
        let segment = PauseShorteningFixture.silentMP3Frames
        let bytes = segment + segment + Data("TAG".utf8) + Data(count: 125)
        let server = try HTTPFixtureServer(data: bytes, fileName: "episode.mp3", contentType: "audio/mpeg", etag: nil)
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }
        let reader = GrowingMP3Reader(download: source)
        try await reader.start(at: 0)
        var frames = 0
        while frames < 88_200 {
            let more = try await reader.next { frames += $0.count / 2 }
            try #require(more)
        }
        let estimate = try #require(source.durationEstimate)
        #expect(abs(estimate - 20.897959) < 0.00001)
        try await reader.start(at: 264_600)
        var played = 0
        while played == 0 {
            let more = try await reader.next { played += $0.count / 2 }
            try #require(more)
        }
        #expect(server.recordedRequests.count == 1)
    }

    @Test("A uniform intro loses its duration estimate on a rate change or broken packet", arguments: [false, true])
    func withdrawEstimate(damaged: Bool) async throws {
        // Exactly 417 high-rate packets also fit a whole number of 417-byte low-rate packets.
        let high = Data([0xFF, 0xFB, 0xB0, 0]) + Data(count: 622)
        let tail = damaged ? Data(count: 417 * high.count) : Data(Array(repeating: high, count: 417).joined())
        let bytes = PauseShorteningFixture.silentMP3Frames + tail
        let server = try HTTPFixtureServer(data: bytes, fileName: "episode.mp3", contentType: "audio/mpeg", etag: nil)
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }
        let reader = GrowingMP3Reader(download: source)
        try await reader.start(at: 120_000)
        try #require(source.durationEstimate != nil)
        if damaged {
            await #expect(throws: PauseShorteningError.noAudio) { try await reader.start(at: 520_000) }
        } else {
            try await reader.start(at: 520_000)
            var remaining = 0
            while try await reader.next({ remaining += $0.count / 2 }) {}
            #expect(remaining == (400 + 417) * 1_152 - 520_000)
        }
        #expect(source.durationEstimate == nil)
    }

    @Test("Ordinary CBR packet padding preserves the duration estimate through the end")
    func paddedEstimate() async throws {
        let bytes = try Data(infoMP3().dropFirst(417))
        let server = try HTTPFixtureServer(data: bytes, fileName: "episode.mp3", contentType: "audio/mpeg", etag: nil)
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }
        let reader = GrowingMP3Reader(download: source)
        try await reader.start(at: 120_000)
        let duration = try #require(source.durationEstimate)
        while try await reader.next({ _ in }) {}
        #expect(source.durationEstimate == duration)
    }

    @Test("A thirty-second skip on a variable-rate stream keeps the exact remaining audio", arguments: [
        (gapless: false, remaining: 750_600, estimatedFrames: Int?.none),
        (gapless: true, remaining: 749_016, estimatedFrames: 2_072_016)
    ])
    func variableRateForwardSkip(gapless: Bool, remaining: Int, estimatedFrames: Int?) async throws {
        let low = Data([0xFF, 0xFB, 0x90, 0]) + Data(repeating: 0, count: 413)
        let high = Data([0xFF, 0xFB, 0xB0, 0]) + Data(repeating: 0, count: 622)
        var bytes = Data(Array(repeating: low + high, count: 900).joined())
        if gapless {
            let header = PauseShorteningFixture.xingMP3(frameCount: 1_800, gapless: true)
            bytes = header.prefix(417) + bytes
        }
        let server = try HTTPFixtureServer(data: bytes, fileName: "episode.mp3", contentType: "audio/mpeg",
                                           etag: gapless ? #""episode""# : nil)
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }
        let reader = GrowingMP3Reader(download: source)
        try await reader.start(at: 0)
        _ = try await reader.next { _ in }
        try await reader.start(at: 1_323_000)
        #expect(source.durationEstimate.map { Int(($0 * 44_100).rounded()) } == estimatedFrames)
        #expect(server.recordedRequests.allSatisfy {
            guard let range = $0.byteRange?.resolved(contentLength: bytes.count) else { return false }
            return !range.contains(bytes.count - 1)
        })
        var frames = 0
        while try await reader.next({ frames += $0.count / 2 }) {}
        #expect(frames == remaining)
    }

    @Test("A stream with a damaged seek region refuses to play from an unverified frame")
    func missingAnchor() async throws {
        var bytes = Data((0..<20).flatMap { _ in PauseShorteningFixture.silentMP3Frames })
        bytes.replaceSubrange(3_231_000 ..< 3_312_000, with: Data(repeating: 0, count: 81_000))
        let server = try HTTPFixtureServer(data: bytes, fileName: "episode.mp3", contentType: "audio/mpeg")
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }
        let reader = GrowingMP3Reader(download: source)
        await #expect(throws: PauseShorteningError.noAudio) { try await reader.start(at: 9_091_595) }
    }
}
