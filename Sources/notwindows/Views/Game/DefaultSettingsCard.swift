import SwiftUI

/// Going back to the default settings, and choosing what they are.
struct DefaultSettingsCard: View {
    @Environment(GameLibrary.self) private var library
    let gameID: UUID

    var body: some View {
        if let game = library.game(gameID) {
            let isAtDefaults = library.startingSettings(for: game).comparable == game.settings.comparable && game.arguments.isEmpty
            SettingsCard(title: "Defaults", symbol: "slider.horizontal.2.square", tint: .orange,
                         footer: "The defaults carry the renderer, sync, display, input and system settings. DLL overrides, environment variables, .ini changes and the 32-bit helpers stay with the game they're for.") {
                if library.defaultSettings != nil { StatusPill(text: "Yours", tint: .orange) }
            } content: {
                SettingRow(title: "Reset to defaults", detail: isAtDefaults ? "This game already has the default settings." : "Goes back to the settings new games start with. Its engine, playtime and files stay.") {
                    Button("Reset") { library.resetSettings(gameID) }
                        .disabled(isAtDefaults || library.state(of: gameID).isBusy)
                }
                RowDivider()
                SettingRow(title: "Use for new games", detail: "Games you add from now on start with this game's settings.") {
                    HStack(spacing: 10) {
                        if library.defaultSettings != nil {
                            Button("Use notwindows' Own") { library.setDefaultSettings(from: nil) }.buttonStyle(.link)
                        }
                        Button("Save as Defaults") {
                            library.setDefaultSettings(from: gameID)
                            library.show(Toast(symbol: "checkmark.circle.fill", title: "Defaults saved", detail: "New games start with \(game.name)'s settings.", tint: .green), for: gameID)
                        }
                        .disabled(library.defaultSettings?.comparable == game.settings.asDefaults.comparable)
                    }
                }
            }
        }
    }
}
