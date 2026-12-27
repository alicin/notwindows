import CoreGraphics
import Foundation

enum SteamWindow {
    /// Which of the processes has a window on screen. macOS tells this without the screen recording permission.
    static func owner(among processes: Set<Int32>) -> Int32? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.first { isWindow($0, of: processes) }?[kCGWindowOwnerPID as String] as? Int32
    }

    /// Leaves out what isn't a real window: menu bar icons and notifications, which are on layers of their own, and tiny
    /// helper windows.
    static func isWindow(_ info: [String: Any], of processes: Set<Int32>) -> Bool {
        guard let pid = info[kCGWindowOwnerPID as String] as? Int32, processes.contains(pid), info[kCGWindowLayer as String] as? Int == 0,
              let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }) else { return false }
        return bounds.width >= 100 && bounds.height >= 100
    }
}
