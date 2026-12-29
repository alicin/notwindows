import Foundation

/// Limits on what settings from other people (shared files, community setups, fix databases) may change, so a setup
/// can't reach beyond the game it's for.
enum ImportSafety {
    private static let configExtensions: Set<String> = ["ini", "cfg", "conf", "config", "txt", "prefs", "settings", "properties"]

    /// Variables that choose which programs and libraries run on the Mac, or where the prefix is.
    private static let blockedVariables: Set<String> = [
        "PATH", "HOME", "TMPDIR", "SHELL", "ENV", "BASH_ENV",
        "WINE", "WINE64", "WINEPREFIX", "WINELOADER", "WINESERVER", "CX_ROOT", "ROSETTA_X87_PATH",
        "VK_DRIVER_FILES", "VK_ADD_DRIVER_FILES", "VK_ICD_FILENAMES", "VK_LAYER_PATH", "VK_ADD_LAYER_PATH",
    ]
    private static let blockedPrefixes = ["DYLD_", "LD_", "WINEDLLPATH", "CX_APPLEGPT", "GST_", "NOTWINDOWS_"]

    static func allowsVariable(_ key: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return !key.isEmpty && !key.contains("=") && !blockedVariables.contains(key) && !blockedPrefixes.contains { key.hasPrefix($0) }
    }

    static func allows(_ setting: IniSetting) -> Bool {
        let parts = setting.file.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        guard let name = parts.last, !parts.contains(".."),
              configExtensions.contains((String(name) as NSString).pathExtension.lowercased()) else { return false }
        // A line break would add lines of its own to the file.
        return [setting.file, setting.section, setting.key, setting.value].allSatisfy {
            $0.rangeOfCharacter(from: .newlines) == nil && !$0.contains("\0")
        }
    }

    /// Winetricks also takes options, script paths and commands such as `annihilate`, which deletes the prefix.
    static func allowsVerb(_ verb: String) -> Bool {
        verb.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.+=-]*$"#, options: .regularExpression) != nil
            && !["annihilate", "folder", "shell"].contains(verb) && !verb.hasPrefix("prefix=") && !verb.hasSuffix(".verb")
    }
}

extension SharedSettings {
    /// The settings without anything `ImportSafety` rejects, and a line about each thing left out.
    func sanitized() -> (settings: SharedSettings, rejected: [String]) {
        var copy = self
        var rejected: [String] = []
        copy.settings.environment = settings.environment.filter {
            if ImportSafety.allowsVariable($0.key) { return true }
            rejected.append("Environment variable \($0.key)")
            return false
        }
        copy.settings.iniEdits = settings.iniEdits.filter {
            if ImportSafety.allows($0.setting) { return true }
            rejected.append("Change to \($0.setting.file)")
            return false
        }
        copy.winetricks = winetricks.filter {
            if ImportSafety.allowsVerb($0) { return true }
            rejected.append("Winetricks command \($0)")
            return false
        }
        return (copy, rejected)
    }
}
