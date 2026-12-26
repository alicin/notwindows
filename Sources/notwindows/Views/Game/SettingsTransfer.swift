import AppKit

/// The panels, confirmations and follow-ups around shared settings files.
@MainActor
enum SettingsTransfer {
    /// What travels that the player may not expect, and what stays behind because it names their home folder.
    static func disclosure(for game: Game) -> String {
        let (shared, removed) = SharedSettings(game: game, winetricks: []).withoutPrivatePaths()
        var lines: [String] = []
        let variables = shared.settings.environment.map { "\($0.key)=\($0.value)" }
        if !variables.isEmpty { lines.append("Environment variables included: " + variables.joined(separator: ", ")) }
        if !removed.isEmpty { lines.append("Left out because of your home folder's path: " + removed.joined(separator: ", ")) }
        return lines.isEmpty ? "" : "\n\n" + lines.joined(separator: "\n")
    }

    static func export(_ game: Game, library: GameLibrary) {
        guard library.game(game.id) != nil else { return }
        let panel = NSSavePanel()
        panel.message = "Export \(game.name)'s settings so someone else can import them. Your Mac's model, chip and macOS version go with them." + disclosure(for: game)
        panel.nameFieldStringValue = "\(game.name).\(SharedSettings.fileExtension)"
        panel.allowedContentTypes = [.notwindowsSettings]
        let note = NSTextField(string: "")
        note.placeholderString = "Optional note, e.g. “Smooth at 1920x1243, 60 fps”"
        note.frame = NSRect(x: 0, y: 0, width: 420, height: 22)
        let label = NSTextField(labelWithString: "Note:")
        let accessory = NSStackView(views: [label, note])
        accessory.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        panel.accessoryView = accessory
        guard panel.runModal() == .OK, let url = panel.url,
              let shared = library.sharedSettings(of: game.id, note: note.stringValue) else { return }
        do {
            try shared.encoded().write(to: url, options: .atomic)
            library.show(Toast(symbol: "square.and.arrow.up", title: "Settings exported", detail: url.lastPathComponent), for: game.id)
        } catch {
            library.report("Couldn't export the settings", error)
        }
    }

    /// Opens GitHub with the setup filled in as a new file in community/setups, to be proposed as a pull request.
    static func shareWithCommunity(_ game: Game, library: GameLibrary) {
        let machine = SharedSettings.Machine.current
        let alert = NSAlert()
        alert.messageText = "Share \(game.name)'s setup with other players?"
        alert.informativeText = "GitHub opens with the setup filled in, ready to propose for the shared list (you need a GitHub account). "
            + "It holds the settings, launch arguments, environment variables, engine, Winetricks components and .ini changes, and this Mac's model, chip and macOS version"
            + " (\([machine.chip ?? machine.model, machine.macOS.map { "macOS \($0)" }].compactMap { $0 }.joined(separator: ", "))). Paths and play history stay here."
            + disclosure(for: game)
            + (game.isKnownGood ? "" : "\n\nThis setup hasn't had a long session yet. Setups that ran well for a while help others most.")
        let note = NSTextField(string: "")
        note.placeholderString = "Optional note, e.g. “Smooth at 1920x1243, 60 fps”"
        note.frame = NSRect(x: 0, y: 0, width: 300, height: 22)
        alert.accessoryView = note
        alert.addButton(withTitle: "Open GitHub")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = note
        guard alert.runModal() == .alertFirstButtonReturn, let shared = library.sharedSettings(of: game.id, note: note.stringValue) else { return }
        do {
            guard let url = try CommunitySetups.submissionURL(for: shared) else { return }
            NSWorkspace.shared.open(url)
        } catch {
            library.report("Couldn't prepare the setup", error)
        }
    }

    static func chooseAndImport(into game: Game, library: GameLibrary) {
        guard let url = Panels.chooseFile(message: "Choose a settings file to apply to \(game.name)", types: [.notwindowsSettings]),
              let shared = read(url, library: library) else { return }
        library.pendingImport = PendingImport(gameID: game.id, shared: shared, isOtherGame: !shared.matches(game))
    }

    /// A settings file opened from Finder goes to the game it was exported from, or else to the selected game.
    static func open(_ url: URL, library: GameLibrary, navigation: AppNavigation) {
        guard let shared = read(url, library: library) else { return }
        let matches = library.games.filter { shared.matches($0) }
        if matches.count == 1, let game = matches.first {
            navigation.selection = .game(game.id)
            library.pendingImport = PendingImport(gameID: game.id, shared: shared)
        } else if let game = library.game(navigation.selection?.gameID) {
            library.pendingImport = PendingImport(gameID: game.id, shared: shared, isOtherGame: !shared.matches(game))
        } else {
            library.alert = AppAlert(title: "Add “\(shared.game)” first",
                                     message: "These settings belong to a game that isn't in your library. Add the game, then open the file again or import it from the game's Advanced tab.")
        }
    }

    private static func read(_ url: URL, library: GameLibrary) -> SharedSettings? {
        do {
            return try SharedSettings.decode(Data(contentsOf: url))
        } catch {
            library.report("Couldn't read “\(url.lastPathComponent)”", error)
            return nil
        }
    }

    /// Takes over settings the player has reviewed, and installs the Winetricks components they agreed to.
    static func apply(_ shared: SharedSettings, to id: UUID, installing verbs: [String], library: GameLibrary) {
        library.rememberForUndo(id, title: "Settings imported from \(shared.game)", touchesFiles: !shared.settings.iniEdits.isEmpty)
        library.importSettings(shared, into: id)
        library.show(Toast(symbol: "square.and.arrow.down", title: "Settings imported", detail: "From \(shared.game)"), for: id)
        if !verbs.isEmpty { library.startWinetricks(verbs, force: false, unattended: true, for: id) }
    }
}
