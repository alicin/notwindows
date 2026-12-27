import CoreGraphics
import Foundation

enum SteamWindow {
    /// Whether any of the processes has a window on screen. macOS tells this without the screen recording permission.
    static func isOnScreen(processes: Set<Int32>) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { isWindow($0, of: processes) }
    }

    /// Leaves out what isn't a real window: menu bar icons and notifications, which are on layers of their own, and tiny
    /// helper windows.
    static func isWindow(_ info: [String: Any], of processes: Set<Int32>) -> Bool {
        guard let pid = info[kCGWindowOwnerPID as String] as? Int32, processes.contains(pid), info[kCGWindowLayer as String] as? Int == 0,
              let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }) else { return false }
        return bounds.width >= 100 && bounds.height >= 100
    }
}

extension Game {
    /// What Steam is started with. It always skips its small loading window: that one belongs to another program than the
    /// main window, and Wine would keep a second Dock icon for it until Steam quits. Unless `hidden`, Steam is asked to
    /// open its main window instead. Its progress when it updates itself and its sign-in window show either way.
    func steamArguments(hidden: Bool) -> String {
        let own = Set(CommandLineSplitter.split(arguments.lowercased()))
        // These already say how Steam should open.
        let opensItsOwnWay = !own.isDisjoint(with: ["-silent", "-applaunch", "-bigpicture", "-gamepadui", "-tenfoot"]) || own.contains { $0.hasPrefix("steam://") }
        if !hidden && opensItsOwnWay { return arguments }
        // In front, because everything after -applaunch goes to the game.
        return [hidden ? "-silent" : "-silent steam://open/main", arguments].filter { !$0.isEmpty }.joined(separator: " ")
    }
}
