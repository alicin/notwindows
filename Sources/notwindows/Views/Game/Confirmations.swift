import AppKit
import SwiftUI

/// Questions asked before something is moved to the Trash or deleted.
@MainActor
enum Confirmation {
    struct Option {
        let title: String
        var isOn: Bool
    }

    /// Returns the options as they were left, or nil when cancelled.
    static func ask(_ title: String, _ text: String, button: String, isDestructive: Bool = true, options: [Option] = []) -> [Bool]? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.addButton(withTitle: button).hasDestructiveAction = isDestructive
        alert.addButton(withTitle: "Cancel")
        let boxes = options.map { option in
            let box = NSButton(checkboxWithTitle: option.title, target: nil, action: nil)
            box.state = option.isOn ? .on : .off
            return box
        }
        if !boxes.isEmpty {
            let stack = NSStackView(views: boxes)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
            alert.accessoryView = stack
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return boxes.map { $0.state == .on }
    }

    /// Runs a dialog from asynchronous code. Opened directly inside a task, it would hold up every other main-actor task,
    /// such as noticing that a game has quit, for as long as it's open.
    static func outsideTask<Answer>(_ dialog: @escaping @MainActor () -> Answer) async -> Answer {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform {
                MainActor.assumeIsolated { continuation.resume(returning: dialog()) }
            }
        }
    }

    static let backupOption = Option(title: "Back up save files first", isOn: true)
}

@MainActor
enum RemoveGameConfirmation {
    static func present(game: Game, library: GameLibrary, onRemoved: @escaping @MainActor () -> Void) {
        if let user = library.activeUser(of: game) {
            library.alert = AppAlert(title: "\(game.name) is in use", message: "Stop \(user.name) first, then remove \(user.id == game.id ? "it" : game.name).")
            return
        }
        let guests = game.externalPrefixPath == nil ? library.prefixMates(of: game).map(\.name) : []
        // Only then is anything deleted that saves could be in.
        let trashesPrefix = game.externalPrefixPath == nil && guests.isEmpty && game.isPrefixInitialized
        guard let options = Confirmation.ask("Remove “\(game.name)”?", text(for: game, guests: guests, library: library), button: "Move to Trash",
                                             options: trashesPrefix ? [Confirmation.backupOption] : []) else { return }
        Task {
            if await library.remove(game, backingUp: options.first ?? false) { onRemoved() }
        }
    }

    private static func text(for game: Game, guests: [String], library: GameLibrary) -> String {
        var text: String
        if !guests.isEmpty {
            text = "This game's notwindows settings will be moved to the Trash. Its Windows prefix stays, because \(guests.formatted(.list(type: .and))) \(guests.count == 1 ? "uses" : "use") it."
        } else if game.externalPrefixPath == nil {
            text = "The game's Windows prefix, including everything installed in it, will be moved to the Trash."
        } else if game.externalPrefixPath?.contains(".app/") == true {
            text = "This game's notwindows settings will be moved to the Trash. The imported wrapper is left untouched."
        } else {
            text = "This game's notwindows settings will be moved to the Trash. The prefix it runs in is left untouched."
        }
        if let executable = game.executableURL, executable.exists, !game.isSteamLauncher {
            let goesAlong = game.externalPrefixPath == nil && guests.isEmpty && SaveFiles.isInside(executable, game.driveC)
            if !goesAlong {
                let folder = (executable.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
                text += "\n\nThe game itself stays installed and keeps taking up space, in \(folder). To delete it too, choose Uninstall… instead."
            }
        }
        let children = game.isSteamLauncher ? library.steamGames(of: game.id).count : 0
        if children > 0 {
            text += "\n\nIts \(children) Steam game\(children == 1 ? "" : "s") will leave the library too, with \(children == 1 ? "its" : "their") settings and playtime."
        }
        return text
    }
}

@MainActor
enum UninstallConfirmation {
    static func present(game: Game, library: GameLibrary, onRemoved: @escaping @MainActor () -> Void) {
        if library.state(of: game.id).isBusy {
            library.alert = AppAlert(title: "\(game.name) is in use", message: "Stop \(game.name) first, then uninstall it.")
            return
        }
        Task {
            let method = await library.uninstallMethod(for: game.id)
            let title = "Uninstall “\(game.name)”?"
            let removal = Confirmation.Option(title: "Also remove it from notwindows, with its settings and playtime", isOn: false)
            @MainActor func run(_ options: [Bool]) async {
                await library.uninstall(game.id, by: method, backingUp: options.first ?? false, removing: options.last ?? false)
                if library.game(game.id) == nil { onRemoved() }
            }

            switch method {
            case .steam:
                guard await Confirmation.outsideTask({
                    Confirmation.ask(title, "Steam opens and asks you to confirm, then deletes the game's files. Its settings and playtime stay in notwindows for if you install it again.",
                                     button: "Continue in Steam", isDestructive: false)
                }) != nil else { return }
                await library.uninstall(game.id, by: method)
            case .program(let program):
                let name = program.name.isEmpty ? "The game" : "“\(program.name)”"
                let options = await Confirmation.outsideTask {
                    Confirmation.ask(title, "\(name) has its own uninstaller, which opens next and can ask questions of its own.", button: "Run Uninstaller",
                                     options: [Confirmation.backupOption, removal])
                }
                if let options { await run(options) }
            case .trash(let folder):
                let size = await Task.detached(priority: .userInitiated) { FileManager.default.allocatedSize(of: folder) }.value
                let options = await Confirmation.outsideTask {
                    Confirmation.ask(title, "It has no uninstaller, so this folder will be moved to the Trash:\n\n\(windowsPath(folder, game)) (\(Format.bytes(size)))\n\nThe space is freed when you empty the Trash.",
                                     button: "Move to Trash", options: [Confirmation.backupOption, removal])
                }
                if let options { await run(options) }
            case .showInFinder(let file):
                let answer = await Confirmation.outsideTask {
                    Confirmation.ask("Delete “\(game.name)” in Finder", "Its files are in a folder that notwindows didn't make and that can hold other things too, so notwindows won't delete them. You can do that in Finder, and then remove the game from the library.",
                                     button: "Show in Finder", isDestructive: false)
                }
                if answer != nil { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            case .launcher(let name):
                library.alert = AppAlert(title: "Uninstall “\(game.name)” in its launcher", message: "It was installed by \(name), which would go on listing it if notwindows deleted its files. Open the launcher and uninstall it there.")
            case .unavailable(let reason):
                library.alert = AppAlert(title: "“\(game.name)” can't be uninstalled", message: reason)
            }
        }
    }

    private static func windowsPath(_ folder: URL, _ game: Game) -> String {
        SteamLibraryScanner.windowsPath(of: folder, prefix: game.prefixURL) ?? folder.path
    }
}

// MARK: - Settings page cards

/// Backing up and restoring a game's saves.
struct SaveBackupsCard: View {
    @Environment(GameLibrary.self) private var library
    let gameID: UUID
    @State private var backups: [SaveBackup] = []

    var body: some View {
        if let game = library.game(gameID) {
            let isBusy = library.state(of: gameID).isBusy
            SettingsCard(title: "Save backups", symbol: "externaldrive.fill.badge.timemachine", tint: .green,
                         footer: "The last \(SaveFiles.kept) backups are kept. Saves that are only online, or in places notwindows can't tell are this game's, aren't included.") {
                if !backups.isEmpty { StatusPill(text: "\(backups.count)", tint: .green) }
            } content: {
                SettingRow(title: "Back up saves", detail: "Copies the game's save files to a zip in the library's Backups folder.") {
                    Button("Back Up Now") { library.backUpSaves(gameID) { refresh() } }
                        .disabled(isBusy || !game.isPrefixInitialized)
                }
                ForEach(backups) { backup in
                    RowDivider()
                    SettingRow(title: backup.date.formatted(date: .abbreviated, time: .shortened), detail: detail(of: backup)) {
                        HStack(spacing: 10) {
                            Button("Restore…") { confirmRestore(backup, game: game) }
                                .disabled(isBusy || !game.isPrefixInitialized)
                            Menu {
                                Button("Show in Finder", systemImage: "folder") { if let archive = backup.archive { NSWorkspace.shared.activateFileViewerSelecting([archive]) } }
                                Button("Delete…", systemImage: "trash", role: .destructive) { confirmDelete(backup) }
                            } label: {
                                Image(systemName: "ellipsis").accessibilityLabel("More for this backup")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                        }
                    }
                }
            }
            .task(id: isBusy) { refresh() }
        }
    }

    private func detail(of backup: SaveBackup) -> String {
        [backup.reason.title, "\(backup.fileCount) file\(backup.fileCount == 1 ? "" : "s")", Format.bytes(backup.size)].compactMap { $0 }.joined(separator: " · ")
    }

    private func refresh() {
        guard let game = library.game(gameID) else { return }
        Task { backups = await Task.detached(priority: .utility) { SaveFiles.backups(of: game) }.value }
    }

    private func confirmRestore(_ backup: SaveBackup, game: Game) {
        var text = "Files from the backup replace the ones there now, which are backed up first."
        let others = library.saveUsers(of: game).filter { $0.id != game.id }.map(\.name)
        if backup.coversPrefix, library.sharesPrefix(game) {
            text += "\n\nnotwindows couldn't tell this game's saves apart, so the backup has everything saved in the prefix. Restoring it also takes "
                + (others.isEmpty ? "other games" : others.prefix(3).formatted(.list(type: .and))) + " back to that day."
        }
        if game.isSteamGame { text += "\n\nIf the game uses Steam Cloud, Steam may ask which saves to keep the next time you play." }
        guard Confirmation.ask("Restore \(game.name)'s saves from \(backup.date.formatted(date: .abbreviated, time: .shortened))?", text, button: "Restore", isDestructive: false) != nil else { return }
        library.restoreSaves(backup, for: gameID) { refresh() }
    }

    private func confirmDelete(_ backup: SaveBackup) {
        guard Confirmation.ask("Delete this backup?", "The backup from \(backup.date.formatted(date: .abbreviated, time: .shortened)) will be deleted right away.", button: "Delete") != nil else { return }
        SaveFiles.delete(backup)
        refresh()
    }
}

struct FrameLimitCard: View {
    @Binding var limit: Int
    /// The display the renderer keeps in step with, if it does.
    let display: DisplayTiming?
    /// Why the game's renderer can't limit frames, if it can't.
    let locked: String?

    private var choices: [Int] {
        let rates = display?.fittingRates ?? [30, 40, 50, 60, 75, 90, 100, 120, 144]
        // Imported settings, or ones made with another display, can have a limit that isn't in the list.
        return (rates + (limit > 0 && !rates.contains(limit) ? [limit] : [])).sorted()
    }

    /// What the game gets, which can be less than it's set to.
    private func rate(for limit: Int) -> Int { display?.shownRate(for: limit) ?? limit }

    private var footer: String {
        var text = "Keeps the Mac cooler and quieter. If the game has a limit of its own, the lower one applies. Turn off half-rate VSync in the game, which can halve this one."
        if let display, display.fittingRates != nil { text += " DXMT and D3DMetal keep in step with the display, so these are the rates that fit \(display.refreshRate) Hz." }
        return text
    }

    var body: some View {
        SettingsCard(title: "Frame rate", symbol: "speedometer", tint: .green, footer: footer, locked: locked) {
            StatusPill(text: locked != nil || limit == 0 ? "No limit" : "\(rate(for: limit)) fps", tint: locked != nil || limit == 0 ? .secondary : .green)
        } content: {
            SettingRow(title: "Limit frames per second") {
                Picker("Limit frames per second", selection: locked == nil ? $limit : .constant(0)) {
                    Text("Off").tag(0)
                    Divider()
                    ForEach(choices, id: \.self) { choice in
                        Text(rate(for: choice) == choice ? "\(choice) fps" : "\(choice) fps (\(rate(for: choice)) on this display)").tag(choice)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}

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

/// Choosing a cover, for the menus that have it.
struct CoverMenu: View {
    @Environment(GameLibrary.self) private var library
    let game: Game

    var body: some View {
        Button("Choose Cover…", systemImage: "photo") {
            if let url = Panels.chooseFile(message: "Choose a cover for \(game.name)", types: [.image]), let data = try? Data(contentsOf: url) {
                library.setCover(data, for: game.id)
            }
        }
        if game.coverChoice != .automatic {
            Button("Use Steam's Cover", systemImage: "arrow.uturn.backward") { library.resetCover(.automatic, for: game.id) }
        }
        if library.covers[game.id] != nil {
            Button("Show the Icon Instead", systemImage: "app") { library.resetCover(.none, for: game.id) }
        }
    }
}
