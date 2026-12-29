import AppKit
import CoreServices

/// Small apps made from the link helper: they pass something on to notwindows and quit.
enum HelperApp {
    /// Writes the app, signed for this Mac and known to macOS. Replaces what's at `app`.
    static func write(_ app: URL, name: String, identifier: String, info extra: [String: Any], icon: Data? = nil) throws {
        let binary = try binary()
        var info: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "CFBundleName": name,
            "CFBundleDisplayName": name,
            "CFBundleExecutable": executable,
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0",
            "LSUIElement": true,
            "LSMinimumSystemVersion": "14.0",
            "NotWindowsAppPath": Bundle.main.bundleURL.path,
        ]
        info.merge(extra) { $1 }
        if icon != nil { info["CFBundleIconFile"] = "AppIcon" }

        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try? FileManager.default.removeItem(at: app)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: binary, to: contents.appendingPathComponent("MacOS/\(executable)"))
        if let icon {
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
            try icon.write(to: contents.appendingPathComponent("Resources/AppIcon.icns"))
        }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", app.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        LSRegisterURL(app as CFURL, true)
    }

    static let executable = "notwindows-link-helper"

    /// The program every helper app has a copy of.
    static func binary() throws -> URL {
        guard let binary = Bundle.main.url(forAuxiliaryExecutable: executable) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The link helper is missing from the app bundle."])
        }
        return binary
    }

    static func info(of app: URL) -> [String: Any]? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
    }
}
