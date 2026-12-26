import AppKit
import UserNotifications

/// Tells the player that something slow has finished when they've gone to do something else.
@MainActor
enum Notifications {
    /// Shorter work doesn't need one.
    static let longEnough: TimeInterval = 60

    /// Notifications belong to an app bundle; outside one, as in tests, macOS stops the program.
    private static var center: UNUserNotificationCenter? {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil ? .current() : nil
    }

    /// Asks once, when the first installation starts and the reason is plain.
    static func prepare() {
        center?.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func finished(_ title: String, _ detail: String, since start: Date) {
        guard -start.timeIntervalSinceNow >= longEnough, !NSApp.isActive, let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = detail
        content.sound = .default
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
