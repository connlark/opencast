import Foundation
import Testing
@testable import OpenCastPlayback

struct MP3RangeStreamTests {
    @Test("A short listen does not fetch the episode. Sequential reads cross bounded range windows without losing audio.",
          arguments: [true, false])
    func boundedRead(validator: Bool) async throws {
        let words = Array(UInt32(0) ..< 307_200)
        let bytes = words.withUnsafeBytes { Data($0) } + Data([1, 2, 3])
        let server = try HTTPFixtureServer(data: bytes, fileName: "episode.mp3", contentType: "audio/mpeg",
                                           etag: validator ? #""episode""# : nil)
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }

        let head = try await source.read(at: 0)
        #expect(head.data == bytes.prefix(4096))
        #expect(head.length == bytes.count)
        #expect(server.recordedRequests.count == 1)
        #expect(server.recordedRequests.first?.byteRange?.resolved(contentLength: bytes.count) == 0 ..< 262_144)
        var audio = head.data
        while audio.count < bytes.count {
            let next = try await source.read(at: audio.count)
            try #require(!next.data.isEmpty)
            audio.append(next.data)
        }
        #expect(audio == bytes)
        #expect(try await source.read(at: bytes.count).data.isEmpty)
        #expect(source.streamMetrics.peakBufferedBytes <= 393_216)
        #expect(source.streamMetrics.requestCount == 5)
        let requests = server.recordedRequests
        try #require(requests.count == 5)
        if validator {
            #expect(requests[1].header("If-Range") == #""episode""#)
            #expect(requests[1].header("Range") == "bytes=262144-524287")
        } else {
            #expect(requests[1].header("If-Range") == nil)
            #expect(requests[1].header("Range") == "bytes=261120-523263")
            await #expect(throws: PauseShorteningError.self) { try await source.read(at: 0) }
            #expect(server.recordedRequests.count == 5)
        }
        source.invalidate()
        #expect(source.streamMetrics.bufferedBytes == 0)
        await #expect(throws: PauseShorteningError.self) { try await source.read(at: 0) }
    }

    @Test("A CDN that ignores or misstates the range cannot feed a full response to the decoder", arguments: [
        HTTPFixtureServerScenario.RangeBehavior.ignored, .partialWithoutContentRange, .unknownTotal,
        .rangeNotSatisfiable, .mismatchedContentRange
    ])
    func rejectsResponse(_ behavior: HTTPFixtureServerScenario.RangeBehavior) async throws {
        let server = try HTTPFixtureServer(scenario: HTTPFixtureServerScenario(
            data: Data(repeating: 1, count: 300_000), fileName: "episode.mp3", contentType: "audio/mpeg",
            rangeBehavior: behavior
        ))
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }
        await #expect(throws: PauseShorteningError.self) { try await source.read(at: 0) }
        #expect(source.isInvalidated)
        #expect(source.streamMetrics.receivedBytes == 0)
        #expect(server.recordedRequests.count == 1)
    }

    @Test("A seek cannot splice a new representation onto the original stream")
    func changedMedia() async throws {
        let server = try HTTPFixtureServer(scenario: HTTPFixtureServerScenario(
            data: Data(repeating: 1, count: 600_000), fileName: "episode.mp3", contentType: "audio/mpeg",
            validatorBehavior: .changing(etags: [#""old""#, #""new""#], lastModifieds: [nil, nil])
        ))
        defer { server.stop() }
        let source = ProgressiveMP3Download.streaming(sourceURL: server.url)
        defer { source.invalidate() }
        _ = try await source.read(at: 0)
        await #expect(throws: PauseShorteningError.self) { try await source.read(at: 500_000) }
        #expect(source.isInvalidated)
        #expect(server.recordedRequests.count == 2)
    }
}
