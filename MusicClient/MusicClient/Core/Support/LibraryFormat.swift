import Foundation

/// Localized text for library values. Every phrase is one catalog entry with
/// its numbers as arguments (counts use plural variations), and units come
/// from the system formatters, so word order and plural forms are each
/// language's own.
enum LibraryFormat {
    /// "12 tracks"
    static func trackCount(_ count: Int) -> String {
        String(localized: "format.track_count \(count)")
    }

    /// "47 minutes"
    static func minuteCount(_ count: Int) -> String {
        String(localized: "format.minute_count \(count)")
    }

    /// "Disc 2"
    static func disc(_ number: Int) -> String {
        String(localized: "format.disc \(number)")
    }

    /// "1999 · 12 tracks · 47 minutes": independent facts, as a list.
    static func albumSummary(year: Int?, songs: [Song]) -> String {
        var parts: [String] = []
        if let year {
            parts.append(String(year))
        }
        parts.append(trackCount(songs.count))
        parts.append(minuteCount(songs.totalMinutes))
        return parts.joined(separator: " · ")
    }

    /// "4.2 MB", in the locale's units and number format.
    static func bytes(_ count: Int) -> String {
        Int64(count).formatted(.byteCount(style: .file))
    }

    /// "320 kbps" for a file of `bytes` lasting `duration` seconds.
    static func bitrate(bytes: Int, duration: TimeInterval) -> String? {
        guard duration > 0 else { return nil }
        return String(localized: "format.bitrate_kbps \(Int(Double(bytes) * 8 / duration / 1000))")
    }

    /// "12.5 hours"
    static func hours(_ hours: Double) -> String {
        Measurement(value: hours, unit: UnitDuration.hours)
            .formatted(.measurement(width: .wide, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1))))
    }

    /// The artist to show; an unknown artist (stored as empty) reads as
    /// "Unknown Artist" in the user's language.
    static func artist(_ name: String) -> String {
        Album.isUnknownArtist(name) ? String(localized: "general.unknown_artist") : name
    }
}

extension TimeInterval {
    /// "3:05" (or "1:02:05"), in the locale's digits.
    var formattedDuration: String {
        let duration = Duration.seconds(Int(max(0, self)))
        return self >= 3600
            ? duration.formatted(.time(pattern: .hourMinuteSecond))
            : duration.formatted(.time(pattern: .minuteSecond))
    }
}
