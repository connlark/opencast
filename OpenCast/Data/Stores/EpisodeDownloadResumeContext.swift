import Foundation
import OpenCastPlayback

nonisolated struct EpisodeDownloadResumeContext: Equatable, Sendable {
    nonisolated enum Network: Sendable {
        case any
        case wifiOnly
    }

    let network: Network
    let offset: Int64
    let entityTag: String?
    let lastModified: String?
    let progressiveDownload: ProgressiveMP3Download?

    init(offset: Int64, entityTag: String?, lastModified: String?) {
        network = .any
        self.offset = offset
        self.entityTag = entityTag
        self.lastModified = lastModified
        progressiveDownload = nil
    }

    init?(continuing source: ProgressiveMP3Download, at url: URL, entityTag: String?, network: Network = .wifiOnly) {
        guard let tag = entityTag?.trimmingCharacters(in: .whitespaces),
              (3 ... 4_096).contains(tag.utf8.count),
              tag.first == "\"", tag.last == "\"",
              tag.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35 ... 126).contains($0) }),
              let point = source.resumePoint(at: url)
        else {
            return nil
        }
        self.network = network
        offset = point.offset
        self.entityTag = tag
        lastModified = nil
        progressiveDownload = source
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.network == rhs.network && lhs.offset == rhs.offset && lhs.entityTag == rhs.entityTag && lhs.lastModified == rhs.lastModified
            && lhs.progressiveDownload === rhs.progressiveDownload
    }
}
