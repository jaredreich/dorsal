import Observation
import SwiftUI

/// The user's accent color, persisted in AppSettings.
@MainActor
@Observable
final class ThemeManager {
    nonisolated static let defaultAccentColor = Color(red: 170 / 255, green: 92 / 255, blue: 195 / 255) // #AA5CC3

    private(set) var accentColor: Color

    @ObservationIgnored private let settings: AppSettings

    init(settings: AppSettings) {
        self.settings = settings
        if let stored = settings.accentColor {
            accentColor = Color(uiColor: stored)
        } else {
            accentColor = ThemeManager.defaultAccentColor
        }
    }

    func setAccentColor(_ color: Color) {
        accentColor = color
        settings.accentColor = UIColor(color)
    }
}

extension EnvironmentValues {
    /// The user's accent color. Provided at the root from ThemeManager so views
    /// redraw when it changes.
    @Entry var appAccentColor: Color = ThemeManager.defaultAccentColor
}
