import Foundation
import OpenCastAnalysis
import OpenCastPlayback

nonisolated enum CustomEndpointSample: String, CaseIterable {
    case orbitReport = "OrbitReport"
    case deepDiveAI = "DeepDiveAI"

    struct ReferenceBreak: Identifiable {
        let name: String
        let zone: PlaybackSkipZone
        var id: Int { zone.id }

        init(_ name: String, from start: Int, to end: Int) {
            self.name = name
            zone = PlaybackSkipZone(id: start, startTime: Double(start), endTime: Double(end))
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .orbitReport: "Orbit Report (synthetic)"
        case .deepDiveAI: "Deep Dive AI · 41 min"
        }
    }

    var duration: TimeInterval {
        switch self {
        case .orbitReport: 300
        case .deepDiveAI: 2450
        }
    }

    var breaks: [ReferenceBreak] {
        switch self {
        case .orbitReport:
            [
                .init("Coffee ad", from: 28, to: 58),
                .init("Show promo", from: 132, to: 150),
                .init("Binoculars ad", from: 212, to: 232),
                .init("Membership promo", from: 272, to: 296)
            ]
        case .deepDiveAI:
            [
                .init("GitHub ad", from: 59, to: 86),
                .init("DataStax ad", from: 1391, to: 1431),
                .init("Closing promo", from: 2389, to: 2419)
            ]
        }
    }

    @concurrent
    func request() async throws -> AdAnalysisRequest {
        guard let url = Bundle.main.url(forResource: rawValue, withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try AdAnalysisRequest(json: JSONParser.parse(String(contentsOf: url, encoding: .utf8)))
    }
}
