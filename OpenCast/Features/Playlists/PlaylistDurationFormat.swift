import Foundation

/// Whole minutes; a positive duration never shows as zero.
nonisolated enum PlaylistDurationFormat {
    static func short(_ duration: TimeInterval) -> String {
        let (hours, minutes) = components(duration)
        if hours > 0, minutes > 0 {
            return "\(hours)h \(minutes)m"
        }
        if hours > 0 {
            return "\(hours)h"
        }
        return "\(minutes)m"
    }

    static func spoken(_ duration: TimeInterval) -> String {
        let (hours, minutes) = components(duration)
        let hoursText = hours == 1 ? "1 hour" : "\(hours) hours"
        let minutesText = minutes == 1 ? "1 minute" : "\(minutes) minutes"
        if hours > 0, minutes > 0 {
            return "\(hoursText) \(minutesText)"
        }
        if hours > 0 {
            return hoursText
        }
        return minutesText
    }

    private static func components(_ duration: TimeInterval) -> (hours: Int, minutes: Int) {
        guard duration > 0, duration.isFinite else {
            return (0, 0)
        }
        let totalMinutes = max(Int(min((duration / 60).rounded(), Double(Int32.max))), 1)
        return (totalMinutes / 60, totalMinutes % 60)
    }
}
