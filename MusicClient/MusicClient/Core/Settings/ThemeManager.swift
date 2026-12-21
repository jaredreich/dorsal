import Observation
import SwiftUI

@MainActor
@Observable
final class ThemeManager {
    nonisolated static let defaultAccentColor = Color(red: 170 / 255, green: 92 / 255, blue: 195 / 255)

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
    @Entry var appAccentColor: Color = ThemeManager.defaultAccentColor
}
