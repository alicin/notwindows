import Foundation

extension GameSettings {
    /// These settings without what was put together for one particular game: its files, DLLs, environment and
    /// WineRosetta, which goes in the game's own folder.
    var asDefaults: GameSettings {
        var copy = self
        let plain = GameSettings()
        copy.dllOverrides = plain.dllOverrides
        copy.environment = plain.environment
        copy.iniEdits = plain.iniEdits
        copy.wineRosetta = plain.wineRosetta
        copy.rosettaX87 = plain.rosettaX87
        return copy
    }
}

extension GameLibrary {
    private static var defaultsURL: URL { Paths.root.appendingPathComponent("default-settings.json") }

    static func readDefaultSettings() -> GameSettings? {
        (try? Data(contentsOf: defaultsURL)).flatMap { try? JSONDecoder().decode(GameSettings.self, from: $0) }
    }

    /// Makes the game's settings the ones new games start with. Nil goes back to notwindows' own.
    func setDefaultSettings(from id: UUID?) {
        let settings = id.flatMap { game($0) }?.settings.asDefaults
        do {
            if let settings {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(settings).write(to: Self.defaultsURL, options: .atomic)
            } else if Self.defaultsURL.exists {
                try FileManager.default.removeItem(at: Self.defaultsURL)
            }
            defaultSettings = settings
        } catch {
            report("Couldn't save the defaults", error)
        }
    }

    /// The settings the game would have if it were added now, before Smart Setup.
    func startingSettings(for game: Game) -> GameSettings {
        var settings = defaultSettings ?? GameSettings()
        if let executable = game.executableURL, WineRosetta.isLegacyWoW(executable) {
            settings.wineRosetta = true
            settings.direct3D9Backend = .d9vk
        }
        // Everything in a prefix has to use the same sync mode.
        if let partner = launcher(of: game) ?? prefixOwner(of: game) ?? prefixMates(of: game).first {
            settings.msync = partner.settings.msync
            settings.esync = partner.settings.esync
        }
        return settings
    }

    /// Goes back to the default settings, without launch arguments. The engine stays, since the prefix was made with it.
    func resetSettings(_ id: UUID) {
        guard let game = game(id) else { return }
        rememberForUndo(id, title: "Settings reset to the defaults", touchesFiles: game.settings.iniEdits.contains { !$0.isPending })
        update(id) {
            $0.settings = startingSettings(for: game)
            $0.arguments = ""
        }
    }
}
