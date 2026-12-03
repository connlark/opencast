import Foundation

extension TimeInterval {
    nonisolated var formattedPlaybackDuration: String {
        formattedPlaybackDuration(locale: .current)
    }

    nonisolated func formattedPlaybackDuration(locale: Locale) -> String {
        guard isFinite else {
            return "0:00"
        }

        let totalSeconds = floor(max(self, 0))
        let hours = floor(totalSeconds / 3_600)
        let minutes = Int(totalSeconds.truncatingRemainder(dividingBy: 3_600) / 60)
        let seconds = Int(totalSeconds.truncatingRemainder(dividingBy: 60))
        let padded = IntegerFormatStyle<Int>(locale: locale)
            .grouping(.never)
            .precision(.integerLength(2...))

        if hours > 0 {
            let hourStyle = FloatingPointFormatStyle<Double>(locale: locale)
                .grouping(.never)
                .precision(.fractionLength(0))
            return "\(hours.formatted(hourStyle)):\(minutes.formatted(padded)):\(seconds.formatted(padded))"
        }

        let minuteStyle = IntegerFormatStyle<Int>(locale: locale).grouping(.never)
        return "\(minutes.formatted(minuteStyle)):\(seconds.formatted(padded))"
    }
}

extension Float {
    var formattedSpeed: String {
        self == 1 ? "1x" : "\(self)x"
    }
}
