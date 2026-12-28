import OpenCastPlayback
import SwiftUI

struct CustomEndpointSampleBreaks: View {
    let sample: CustomEndpointSample
    let result: CustomAnalysisLiveTestResult?

    private var detections: [CustomAnalysisLiveTestResult.Ad]? {
        switch result {
        case .success(let ads, _, _), .chaptersFailed(let ads, _): ads
        case nil, .adsFailed: nil
        }
    }

    var body: some View {
        let reference = sample.breaks
        if let detections {
            Section("Detected breaks · Confidence") {
                if detections.isEmpty {
                    Text("No breaks detected")
                } else {
                    rail(detections.map { PlaybackSkipZone(id: $0.id, startTime: $0.startTime, endTime: $0.endTime) })
                    ForEach(detections) { ad in
                        LabeledContent {
                            Text(ad.confidence, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                        } label: {
                            timeRange(ad.startTime, ad.endTime)
                        }
                    }
                }
            }
        }
        Section {
            rail(reference.map(\.zone))
            ForEach(reference) { item in
                LabeledContent {
                    timeRange(item.zone.startTime, item.zone.endTime)
                } label: {
                    Text(item.name)
                }
            }
        } header: {
            Text("Known breaks")
        } footer: {
            if sample == .deepDiveAI {
                Text("[Deep Dive AI, episode 3](https://opensource.org/episode-3-transcript) by the Open Source Initiative · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Transcript adapted with estimated segment times.")
            }
        }
    }

    private func rail(_ zones: [PlaybackSkipZone]) -> some View {
        NowPlayingSkipZoneRail(duration: sample.duration, zones: zones, displayOnlyZones: [])
            .background(.quaternary, in: Capsule())
    }

    private func timeRange(_ start: Double, _ end: Double) -> some View {
        Text("\(EpisodeChaptersCard.startTimeText(start.rounded()))–\(EpisodeChaptersCard.startTimeText(end.rounded()))")
            .monospacedDigit()
    }
}
