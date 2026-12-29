import Foundation

/// Settings from someone else that wait for the player's go-ahead.
struct PendingImport: Identifiable {
    let id = UUID()
    let gameID: UUID
    let shared: SharedSettings
    /// Set when they were made for a different game.
    var isOtherGame = false
}

/// One thing that importing settings would change.
struct SettingsChange: Identifiable, Equatable {
    let title: String
    let old: String
    let new: String
    /// Reaches further than an ordinary setting: programs' environment, DLLs and files.
    var needsAttention = false

    var id: String { title + new }
}

extension GameSettings {
    /// What changes between these settings and `other`, in the words the settings pages use.
    func changes(to other: GameSettings) -> [SettingsChange] {
        var changes: [SettingsChange] = []
        func compare<Value: Equatable>(_ title: String, _ path: KeyPath<GameSettings, Value>, _ text: (Value) -> String) {
            if self[keyPath: path] != other[keyPath: path] {
                changes.append(SettingsChange(title: title, old: text(self[keyPath: path]), new: text(other[keyPath: path])))
            }
        }
        func toggle(_ title: String, _ path: KeyPath<GameSettings, Bool>) { compare(title, path) { $0 ? "On" : "Off" } }

        compare("Direct3D 10 · 11 · 12", \.direct3DBackend, \.title)
        compare("Direct3D 8 / 9", \.direct3D9Backend, \.title)
        toggle("cnc-ddraw for DirectDraw", \.cncDDraw)
        compare("Vulkan driver", \.vulkanDriver, \.title)
        compare("DXVK / D9VK version", \.dxvkVersion, \.title)
        toggle("Asynchronous shader compilation", \.dxvkAsync)
        compare("DXVK HUD", \.dxvkHUD, \.title)
        toggle("Metal performance HUD", \.metalHUD)
        toggle("MoltenVK fast math", \.moltenVKFastMath)
        compare("Frame limit", \.frameLimit) { $0 > 0 ? "\($0) fps" : "Off" }
        toggle("High resolution (Retina) mode", \.retinaMode)
        toggle("Font smoothing", \.fontSmoothing)
        toggle("MSync", \.msync)
        toggle("ESync", \.esync)
        toggle("Advertise AVX to games", \.advertiseAVX)
        toggle("WineRosetta", \.wineRosetta)
        toggle("rosettax87", \.rosettaX87)
        toggle("Command keys act as Control", \.commandAsControl)
        toggle("Option keys act as Alt", \.optionAsAlt)
        compare("Controllers", \.disableMFiControllers) { $0 ? "IOKit/HID" : "MFi" }
        compare("Windows version", \.windowsVersion, \.title)
        compare("Wine log level", \.logLevel, \.title)
        toggle("Skip Wine Mono (.NET)", \.skipMono)
        toggle("Skip Wine Gecko (HTML)", \.skipGecko)

        func list(_ kind: String, _ old: [(name: String, value: String)], _ new: [(name: String, value: String)]) {
            for item in new {
                let before = old.first { $0.name.caseInsensitiveCompare(item.name) == .orderedSame }?.value
                if before != item.value { changes.append(SettingsChange(title: "\(kind) \(item.name)", old: before ?? "Not set", new: item.value, needsAttention: true)) }
            }
            for item in old where !new.contains(where: { $0.name.caseInsensitiveCompare(item.name) == .orderedSame }) {
                changes.append(SettingsChange(title: "\(kind) \(item.name)", old: item.value, new: "Removed", needsAttention: true))
            }
        }
        list("DLL override", dllOverrides.map { ($0.name, $0.mode.title) }, other.dllOverrides.map { ($0.name, $0.mode.title) })
        list("Environment variable", environment.map { ($0.key, $0.value) }, other.environment.map { ($0.key, $0.value) })
        list("Game file", iniEdits.map(Self.describe), other.iniEdits.map(Self.describe))
        return changes
    }

    private static func describe(_ edit: IniEdit) -> (name: String, value: String) {
        ("\(edit.setting.fileName) [\(edit.setting.section)] \(edit.setting.key)", edit.setting.value)
    }
}

/// How a game was set up before settings were imported or reset, to go back to.
struct SettingsUndo {
    let title: String
    let previous: KnownGoodSetup
    /// Whether values were also written into the game's own files, which undoing leaves alone.
    var touchedFiles = false
}

extension GameLibrary {
    /// Everything importing `shared` would change, leaving out what `ImportSafety` rejects.
    func review(_ shared: SharedSettings, for id: UUID) -> (changes: [SettingsChange], rejected: [String], missingEngine: String?, winetricks: [String]) {
        guard let game = game(id) else { return ([], [], nil, []) }
        let (shared, rejected) = shared.sanitized()
        var changes = game.settings.changes(to: shared.settings)
        var missingEngine: String?
        if !game.isSteamGame, shared.engine != game.engineName {
            if let name = shared.engine, !engines.isInstalled(name) {
                missingEngine = Engine.displayName(for: name)
            } else {
                func title(_ name: String?) -> String { name.map(Engine.displayName) ?? "Default" }
                changes.insert(SettingsChange(title: "Wine engine", old: title(game.engineName), new: title(shared.engine)), at: 0)
            }
        }
        if shared.arguments != game.arguments {
            changes.append(SettingsChange(title: "Launch arguments", old: game.arguments.nilIfEmpty ?? "None", new: shared.arguments.nilIfEmpty ?? "None", needsAttention: true))
        }
        let installed = installedWinetricksVerbs(id)
        return (changes, rejected, missingEngine, shared.winetricks.filter { !installed.contains($0) })
    }

    /// Notes how the game is set up now, so the change about to be made can be undone until notwindows quits.
    func rememberForUndo(_ id: UUID, title: String, touchesFiles: Bool = false) {
        guard let game = game(id) else { return }
        settingsUndo[id] = SettingsUndo(title: title, previous: KnownGoodSetup(game: game), touchedFiles: touchesFiles)
    }

    func undoSettings(_ id: UUID) {
        guard let undo = settingsUndo.removeValue(forKey: id) else { return }
        update(id) { undo.previous.restore(to: &$0) }
    }
}
