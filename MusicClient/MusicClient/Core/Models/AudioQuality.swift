import Foundation

enum AudioQuality: String, CaseIterable, Codable, Sendable {
    case original = "Original"
    case kbps256 = "256 kbps"
    case kbps192 = "192 kbps"
    case kbps128 = "128 kbps"

    var bitrate: Int? {
        switch self {
        case .original: return nil
        case .kbps256: return 256000
        case .kbps192: return 192000
        case .kbps128: return 128000
        }
    }

    var description: String {
        switch self {
        case .original: return String(localized: "audio_quality.original")
        case .kbps256: return String(localized: "audio_quality.high")
        case .kbps192: return String(localized: "audio_quality.medium")
        case .kbps128: return String(localized: "audio_quality.low")
        }
    }
}
