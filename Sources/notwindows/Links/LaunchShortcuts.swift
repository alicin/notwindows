import AppKit
import ImageIO

/// Ways to start a game without opening the library first: `notwindows://launch/<game id>` links, and apps that open one.
enum LaunchShortcuts {
    static func link(for id: UUID) -> URL { URL(string: "notwindows://launch/\(id.uuidString)")! }

    static func gameID(in link: URL) -> UUID? {
        guard link.scheme == "notwindows", link.host() == "launch", link.pathComponents.count == 2 else { return nil }
        return UUID(uuidString: link.lastPathComponent)
    }

    static func identifier(for id: UUID) -> String { "com.bunniesinc.notwindows.shortcut.\(id.uuidString.lowercased())" }

    /// Makes an app that starts the game. An app of the same name that isn't this game's shortcut is left alone.
    static func create(for game: Game, in folder: URL, icon: NSImage?) throws -> URL {
        let cleaned = game.name.replacingOccurrences(of: #"[/:\\\p{Cntrl}]+"#, with: "-", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        let name = String((cleaned.isEmpty ? "Game" : cleaned).prefix(80))
        let identifier = identifier(for: game.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let app = ([name] + (2...99).map { "\(name) \($0)" }).lazy.map { folder.appendingPathComponent("\($0).app", isDirectory: true) }
            .first { !$0.exists || HelperApp.info(of: $0)?["CFBundleIdentifier"] as? String == identifier }
        guard let app else { throw CocoaError(.fileWriteFileExists) }
        try HelperApp.write(app, name: game.name, identifier: identifier, info: ["NotWindowsOpenURL": link(for: game.id).absoluteString],
                            icon: icon.flatMap(icns))
        return app
    }

    /// An .icns file with the sizes macOS shows apps at.
    static func icns(_ image: NSImage) -> Data? {
        let data = NSMutableData()
        let sizes = [16, 32, 128, 256, 512]
        guard let destination = CGImageDestinationCreateWithData(data, "com.apple.icns" as CFString, sizes.count, nil) else { return nil }
        for size in sizes {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            // Keeps the proportions of icons that aren't square.
            let scale = CGFloat(size) / max(image.size.width, image.size.height, 1)
            let drawn = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: NSRect(x: (CGFloat(size) - drawn.width) / 2, y: (CGFloat(size) - drawn.height) / 2, width: drawn.width, height: drawn.height))
            NSGraphicsContext.restoreGraphicsState()
            guard let picture = bitmap.cgImage else { return nil }
            CGImageDestinationAddImage(destination, picture, nil)
        }
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

extension GameLibrary {
    /// Starts the game a shortcut or link names. Returns it, or nil when it isn't in the library.
    @discardableResult
    func openLaunchLink(_ link: URL) -> Game? {
        guard let id = LaunchShortcuts.gameID(in: link) else { return nil }
        guard let game = game(id) else {
            alert = AppAlert(title: "Game not found", message: "The game this shortcut starts isn't in the library any more. You can delete the shortcut.")
            return nil
        }
        Task {
            // Right after notwindows opens, a game left running hasn't been picked up yet.
            await resumeTask?.value
            if state(of: id) == .idle { play(id) }
        }
        return game
    }

    func createShortcut(for id: UUID) {
        guard let game = game(id) else { return }
        let icon = icons[id]
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        Task {
            do {
                let app = try await Task.detached(priority: .userInitiated) { try LaunchShortcuts.create(for: game, in: folder, icon: icon) }.value
                NSWorkspace.shared.activateFileViewerSelecting([app])
                show(Toast(symbol: "arrow.up.forward.app.fill", title: "Shortcut created", detail: "Open \(app.deletingPathExtension().lastPathComponent) from Spotlight or your Applications folder.", tint: .blue), for: id)
            } catch {
                report("Couldn't create the shortcut", error)
            }
        }
    }

    /// The games played last, for the Dock menu.
    var recentGames: [Game] {
        shownGames.filter { $0.lastPlayedAt != nil && !$0.executablePath.isEmpty }.sorted { $0.lastPlayedAt! > $1.lastPlayedAt! }
    }
}
