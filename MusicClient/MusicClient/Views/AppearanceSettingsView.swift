import SwiftUI

struct AppearanceSettingsView: View {
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        List {
            Section {
                ColorPicker(
                    "settings.appearance.accent_color",
                    selection: Binding(
                        get: { themeManager.accentColor },
                        set: { themeManager.setAccentColor($0) }
                    ),
                    supportsOpacity: false
                )

                Button("settings.appearance.reset_default") {
                    themeManager.setAccentColor(ThemeManager.defaultAccentColor)
                }
                .foregroundStyle(.red)
            } header: {
                Text("settings.appearance.accent_color")
            } footer: {
                Text("settings.appearance.accent_color.footer")
            }
        }
        .navigationTitle("settings.appearance.title")
        .navigationBarTitleDisplayMode(.inline)
    }
}
