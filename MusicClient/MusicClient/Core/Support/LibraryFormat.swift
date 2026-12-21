import Foundation

enum LibraryFormat {
    static func trackCount(_ count: Int) -> String {
        String(localized: "format.track_count \(count)")
    }

    static func minuteCount(_ count: Int) -> String {
        String(localized: "format.minute_count \(count)")
    }

    static func disc(_ number: Int) -> String {
        String(localized: "format.disc \(number)")
    }

    static func albumSummary(year: Int?, songs: [Song]) -> String {
        var parts: [String] = []
        if let year {
            parts.append(String(year))
        }
        parts.append(trackCount(songs.count))
        parts.append(minuteCount(songs.totalMinutes))
        return parts.joined(separator: " · ")
    }

    static func bytes(_ count: Int) -> String {
        Int64(count).formatted(.byteCount(style: .file))
    }

    static func bitrate(bytes: Int, duration: TimeInterval) -> String? {
        guard duration > 0 else { return nil }
        return String(localized: "format.bitrate_kbps \(Int(Double(bytes) * 8 / duration / 1000))")
    }

    static func hours(_ hours: Double) -> String {
        Measurement(value: hours, unit: UnitDuration.hours)
            .formatted(.measurement(width: .wide, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1))))
    }

    static func artist(_ name: String) -> String {
        Album.isUnknownArtist(name) ? String(localized: "general.unknown_artist") : name
    }
}

extension TimeInterval {
    var formattedDuration: String {
        let duration = Duration.seconds(Int(max(0, self)))
        return self >= 3600
            ? duration.formatted(.time(pattern: .hourMinuteSecond))
            : duration.formatted(.time(pattern: .minuteSecond))
    }
}
