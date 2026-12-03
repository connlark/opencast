import Foundation

extension TimeInterval {
    nonisolated var formattedEpisodeRemaining: String {
        guard isFinite else {
            return "0m left"
        }

        let totalMinutes = Int(exactly: max((max(self, 0) / 60).rounded(.up), 1)) ?? .max
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60

        if hours > 0, minutes > 0 {
            return "\(hours)h \(minutes)m left"
        }

        if hours > 0 {
            return "\(hours)h left"
        }

        return "\(totalMinutes)m left"
    }
}
