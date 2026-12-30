import OpenCastAnalysis

nonisolated struct PlaylistBuilderSection: Identifiable, Equatable, Sendable {
    nonisolated enum Card: Equatable, Sendable {
        case running
        case closed(limitWarning: Bool)
        case open(stopped: Bool)
        case none
    }

    let id: Int
    let requestIDs: [Int]
    let text: String
    let ending: PlaylistBuilderSession.Ending?
    let limit: PlaylistBuilderLimit?
    let durationIssue: PlaylistBuilderDurationIssue?
    let closingText: String?
    let steps: [PlaylistBuilderStep]
    let madeDraft: Bool
    let draftStood: Bool
    let isLast: Bool
    let isDrawn: Bool

    var isRunning: Bool {
        ending == nil
    }

    var card: Card {
        switch ending {
        case nil:
            .running
        case .proposed? where madeDraft:
            .closed(limitWarning: limit == .turns || limit == .toolCalls)
        case .stopped? where madeDraft:
            .closed(limitWarning: false)
        case .failed(let failure)? where madeDraft && failure.allowsResume:
            .closed(limitWarning: false)
        case .stopped?:
            .open(stopped: true)
        default:
            steps.isEmpty && !PlaylistBuilderSectionOutcome.hasBlock(for: self) ? .none : .open(stopped: false)
        }
    }

    static func all(
        requests: [PlaylistBuilderSessionRequest],
        steps: [PlaylistBuilderStep]
    ) -> [PlaylistBuilderSection] {
        var groups: [[PlaylistBuilderSessionRequest]] = []
        for request in requests {
            if let previous = groups.last?.last, previous.ending == .consentRequired, previous.text == request.text {
                groups[groups.count - 1].append(request)
            } else {
                groups.append([request])
            }
        }
        var sections: [PlaylistBuilderSection] = []
        var draftStood = false
        var earlierIsDrawn = false
        for (index, group) in groups.enumerated() {
            guard let first = group.first, let last = group.last else {
                continue
            }
            let isLast = index == groups.count - 1
            let lower = min(first.firstStepID, steps.count)
            let upper = isLast ? steps.count : min(max(groups[index + 1][0].firstStepID, lower), steps.count)
            let drawnSteps = steps[lower..<upper].filter(\.isDrawn)
            let madeDraft = group.contains { $0.madeDraft }
            draftStood = draftStood || madeDraft
            let isDrawn = last.ending == nil
                || !drawnSteps.isEmpty
                || last.durationIssue != nil
                || last.closingText != nil
                || (isLast && failedOrLimited(last.ending))
                || (isLast && last.ending == .freeTierKey && earlierIsDrawn)
            earlierIsDrawn = earlierIsDrawn || isDrawn
            sections.append(PlaylistBuilderSection(
                id: first.id,
                requestIDs: group.map(\.id),
                text: last.text,
                ending: last.ending,
                limit: last.limit,
                durationIssue: last.durationIssue,
                closingText: last.closingText,
                steps: drawnSteps,
                madeDraft: madeDraft,
                draftStood: draftStood,
                isLast: isLast,
                isDrawn: isDrawn
            ))
        }
        return sections
    }

    private static func failedOrLimited(_ ending: PlaylistBuilderSession.Ending?) -> Bool {
        switch ending {
        case .failed?, .limitReached?:
            true
        default:
            false
        }
    }
}

nonisolated extension PlaylistBuilderStep {
    var isDrawn: Bool {
        guard case .tool = kind else {
            return false
        }
        return state != .refused
    }
}
