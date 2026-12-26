import Foundation

/// A program listed under Windows' "Uninstall a program".
struct InstalledProgram: Hashable {
    var name: String
    var installLocation: String?
    var icon: String?
    var uninstallCommand: String

    /// The command as a program and its arguments, which programs write with and without quotes.
    var arguments: [String] {
        let command = uninstallCommand.trimmingCharacters(in: .whitespaces)
        if !command.hasPrefix("\""), let program = command.range(of: #"^.*?\.exe(?=\s|$)"#, options: [.regularExpression, .caseInsensitive]) {
            let rest = CommandLineSplitter.split(String(command[program.upperBound...]))
            guard command[program].lowercased().hasSuffix("msiexec.exe") else { return [String(command[program])] + rest }
            // Windows Installer lists /I, which offers to change the program; Windows asks for /X instead.
            return ["msiexec"] + rest.map { $0.replacingOccurrences(of: #"^/[iI](?=\{)"#, with: "/X", options: .regularExpression) }
        }
        return CommandLineSplitter.split(command)
    }

    var usesWindowsInstaller: Bool { arguments.first == "msiexec" }

    static func all(inPrefix prefix: URL) -> [InstalledProgram] {
        ["system.reg", "user.reg"].flatMap { file in
            (try? Data(contentsOf: prefix.appendingPathComponent(file))).map { parse(String(decoding: $0, as: UTF8.self)) } ?? []
        }
    }

    /// Reads the Uninstall keys of a registry file as Wine writes it.
    static func parse(_ registry: String) -> [InstalledProgram] {
        var programs: [InstalledProgram] = []
        var values: [String: String]?
        func finish() {
            if let values, let command = values["uninstallstring"], !command.isEmpty {
                programs.append(InstalledProgram(name: values["displayname"] ?? "", installLocation: values["installlocation"]?.nilIfEmpty,
                                                 icon: values["displayicon"]?.nilIfEmpty, uninstallCommand: command))
            }
            values = nil
        }
        for line in registry.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("[") {
                finish()
                let key = line.dropFirst().prefix { $0 != "]" }.lowercased().replacingOccurrences(of: #"\\"#, with: #"\"#)
                if key.range(of: #"^software\\(wow6432node\\)?microsoft\\windows\\currentversion\\uninstall\\[^\\]+$"#, options: .regularExpression) != nil { values = [:] }
            } else if values != nil, line.hasPrefix("\""), let equals = line.range(of: "\"=") {
                var value = String(line[equals.upperBound...])
                // Strings with variables in them are written str(2):"…".
                if value.hasPrefix("str("), let colon = value.firstIndex(of: ":") { value = String(value[value.index(after: colon)...]) }
                guard value.hasPrefix("\"") else { continue }
                values?[line[line.index(after: line.startIndex)..<equals.lowerBound].lowercased()] = ProtocolRegistry.unquote(value)
            }
        }
        finish()
        return programs
    }
}

/// How a game's files can be deleted, which depends on who put them there.
enum UninstallMethod: Equatable {
    /// Steam asks to confirm, and deletes them.
    case steam(appID: Int)
    /// The game's own uninstaller.
    case program(InstalledProgram)
    /// Nothing else keeps track of them, so their folder can go to the Trash.
    case trash(URL)
    /// Outside of any prefix, where other things can be in the same folder.
    case showInFinder(URL)
    /// A launcher that would still list the game if its files just went away.
    case launcher(String)
    case unavailable(String)
}

enum GameUninstaller {
    /// Finds how to uninstall `game`. Reads the registry, so it belongs off the main thread.
    static func method(for game: Game, others: [Game]) -> UninstallMethod {
        if game.isSteamGame {
            return game.steamAppID.map { .steam(appID: $0) } ?? .unavailable("Steam's record of this game is missing. Uninstall it in Steam.")
        }
        guard let executable = game.executableURL, executable.exists else {
            return .unavailable("Its files aren't there any more, or the drive they're on isn't connected.")
        }
        if game.isSteamLauncher {
            return .unavailable("Steam's games are inside its folder. Uninstall them first, then use Uninstall Programs in the ⋯ menu.")
        }
        let folders = { (folder: URL) in blocker(of: folder, game: game, others: others) }

        if let program = InstalledProgram.all(inPrefix: game.prefixURL).compactMap({ program in
            location(of: program, containing: executable, in: game).map { (program, $0) }
        }).max(by: { $0.1.path.count < $1.1.path.count }) {
            return folders(program.1).map(UninstallMethod.unavailable) ?? .program(program.0)
        }
        if let launcher = launcher(of: executable, in: game) { return .launcher(launcher) }

        let folder = gameFolder(of: executable, in: game)
        guard SaveFiles.isInside(executable, game.driveC), let folder else { return .showInFinder(executable) }
        return folders(folder).map(UninstallMethod.unavailable) ?? .trash(folder)
    }

    // MARK: The game's folder

    /// Folders that hold the actual program, inside the game's.
    private static let programFolders: Set<String> = ["bin", "bin32", "bin64", "binaries", "win32", "win64", "x64", "x86", "x86_64", "windows", "release", "retail", "system", "exe", "game"]

    /// The folder that's only the game's, or nil when the executable is loose in a shared one.
    static func gameFolder(of executable: URL, in game: Game) -> URL? {
        var folder = executable.deletingLastPathComponent().standardizedFileURL
        guard !isShared(folder, in: game) else { return nil }
        while programFolders.contains(folder.lastPathComponent.lowercased()) {
            let parent = folder.deletingLastPathComponent()
            if isShared(parent, in: game) { return folder }
            folder = parent
        }
        // Unreal games have their own folder next to the engine's.
        let parent = folder.deletingLastPathComponent()
        if parent.appendingPathComponent("Engine/Binaries").isDirectoryURL, !isShared(parent, in: game) { return parent }
        return folder
    }

    /// Whether a folder is Windows' own, or holds more than one program.
    static func isShared(_ folder: URL, in game: Game) -> Bool {
        let root = game.driveC.resolvingSymlinksInPath().path
        let path = folder.resolvingSymlinksInPath().path
        // C: itself, and what holds it.
        if (root + "/").hasPrefix(path.hasSuffix("/") ? path : path + "/") { return true }
        guard path.hasPrefix(root + "/") else {
            // On the Mac: home, its folders, and anything above them or at the top of a drive.
            let parts = URL(fileURLWithPath: path).pathComponents
            let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().pathComponents
            return parts.count <= 3 || (parts.starts(with: home) && parts.count <= home.count + 1)
        }
        let parts = path.dropFirst(root.count + 1).lowercased().split(separator: "/").map(String.init)
        switch parts[0] {
        case "windows": return true
        case "program files", "program files (x86)": return parts.count == 1 || parts[1] == "common files"
        case "programdata", "games", "gog games", "epic games", "programs": return parts.count == 1
        case "users":
            guard parts.count > 3, parts[2] == "appdata" else { return parts.count <= 3 }
            // AppData\Local, and AppData\Local\Programs, where programs installed for one user go.
            return parts.count == 4 || (parts.count == 5 && parts[4] == "programs")
        default: return false
        }
    }

    /// Why `folder` can't be deleted, if it can't.
    private static func blocker(of folder: URL, game: Game, others: [Game]) -> String? {
        let path = folder.resolvingSymlinksInPath().path
        func holds(_ url: URL?) -> Bool { url.map { ($0.resolvingSymlinksInPath().path + "/").hasPrefix(path + "/") } ?? false }
        if let other = others.first(where: { $0.id != game.id && (holds($0.executableURL) || holds($0.installDirectory.map { URL(fileURLWithPath: $0) }) || holds($0.prefixURL)) }) {
            return "\(other.name) is in the same folder. Remove one of them from the library first if they're the same game."
        }
        return holds(game.prefixURL) ? "Its folder also holds its Windows prefix." : nil
    }

    // MARK: Who installed it

    /// The folder a registered program is in, when the game is part of that program.
    private static func location(of program: InstalledProgram, containing executable: URL, in game: Game) -> URL? {
        let arguments = program.arguments
        // Steam lists its games here too, and a launcher's entry for a game starts the launcher.
        guard let first = arguments.first, !arguments.contains(where: { $0.contains("://") }) else { return nil }
        func url(_ path: String) -> URL? {
            SteamLibraryScanner.unixPath(fromWindows: path.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")), prefix: game.prefixURL)
        }
        guard program.usesWindowsInstaller || url(first)?.exists == true else { return nil }
        // Icons are given as a file and a number: C:\Game\game.exe,0.
        let icon = program.icon?.replacingOccurrences(of: #",\s*-?\d+\s*$"#, with: "", options: .regularExpression)
        let folders = [program.installLocation.flatMap(url), icon.flatMap(url)?.deletingLastPathComponent(),
                       program.usesWindowsInstaller ? nil : url(first)?.deletingLastPathComponent()]
        return folders.compactMap { $0 }.first { !isShared($0, in: game) && isWithin(executable, $0) }
    }

    private static func isWithin(_ file: URL, _ folder: URL) -> Bool {
        file.resolvingSymlinksInPath().path.lowercased().hasPrefix(folder.resolvingSymlinksInPath().path.lowercased() + "/")
    }

    /// Files launchers leave in the folder of a game they installed.
    private static let launcherFiles = [
        (".egstore", "the Epic Games Launcher"), (".build.info", "Battle.net"), (".product.db", "Battle.net"),
        ("uplay_install.state", "Ubisoft Connect"), ("__Installer/installerdata.xml", "the EA app"),
    ]

    private static func launcher(of executable: URL, in game: Game) -> String? {
        var folder = executable.deletingLastPathComponent().standardizedFileURL
        // The game's folder can be a few levels above its program.
        for _ in 0..<6 where !isShared(folder, in: game) {
            if let found = launcherFiles.first(where: { folder.appendingPathComponent($0.0).exists }) { return found.1 }
            folder.deleteLastPathComponent()
        }
        return nil
    }
}

extension GameLibrary {
    func uninstallMethod(for id: UUID) async -> UninstallMethod {
        guard let game = game(id) else { return .unavailable("It isn't in the library.") }
        let games = games
        return await Task.detached(priority: .userInitiated) { GameUninstaller.method(for: game, others: games) }.value
    }

    /// Uninstalls the game. With `removing`, it also leaves the library once its files are gone.
    func uninstall(_ id: UUID, by method: UninstallMethod, backingUp: Bool = false, removing: Bool = false) async {
        guard let game = game(id) else { return }
        guard let activity = begin(id, "Uninstalling…") else {
            alert = AppAlert(title: "\(game.name) is in use", message: "Stop \(game.name) first, then uninstall it.")
            return
        }
        activityTasks[id] = Task {
            defer { end(activity) }
            do {
                if backingUp {
                    progress(activity, "Backing up saves…")
                    try await packSaves(of: game, reason: .beforeUninstall)
                    guard isCurrent(activity) else { return }
                    progress(activity, "Uninstalling…")
                }
                switch method {
                case .steam(let appID): try await uninstallWithSteam(game, appID: appID, activity: activity)
                case .program(let program):
                    guard try await run(program, for: game, activity: activity) else { return }
                    finishUninstalling(game, activity: activity, removing: removing)
                case .trash(let folder):
                    // Looked at again, since anything can have changed while the question was open.
                    guard await uninstallMethod(for: id) == method, isCurrent(activity) else {
                        throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "Its files have changed. Try again."])
                    }
                    try moveToTrash(folder)
                    finishUninstalling(game, activity: activity, removing: removing)
                case .showInFinder, .launcher, .unavailable: break
                }
            } catch {
                report("Couldn't uninstall \(game.name)", error)
            }
        }
        await activityTasks[id]?.value
    }

    private func uninstallWithSteam(_ game: Game, appID: Int, activity: Activity) async throws {
        guard await ensureSteamRunning(for: game, run: activity), let launcher = launcher(of: game),
              let session = session(for: launcher.id), let steam = launcher.executableURL else { return }
        try ProcessRunner.start(session.engine.loader, [steam.path, "steam://uninstall/\(appID)"], environment: session.environment,
                                directory: steam.deletingLastPathComponent(), log: launcher.logsDirectory.appendingPathComponent("tools.log"))
        // Steam's list says when it's gone; its settings and playtime stay for another time.
        show(Toast(symbol: "trash", title: "Confirm in Steam", detail: "Steam asks before it uninstalls \(game.name).", tint: .blue), for: game.id)
    }

    /// Runs the uninstaller and waits for it. Returns whether the game is gone, since it can be cancelled.
    private func run(_ program: InstalledProgram, for game: Game, activity: Activity) async throws -> Bool {
        guard await prepare(game.id, for: activity), isCurrent(activity), let session = session(for: game.id), let executable = game.executableURL else { return false }
        progress(activity, "Uninstalling…")
        _ = try await ProcessRunner.run(session.engine.loader, program.arguments, environment: session.environment, directory: game.driveC,
                                        log: game.logsDirectory.appendingPathComponent("tools.log"))
        // Many uninstallers go on from a copy of themselves in a temporary folder.
        if prefixMates(of: game).contains(where: { state(of: $0.id).isBusy }) {
            if let temp = game.userFolder?.appendingPathComponent("AppData/Local/Temp") { await waitForExit(in: game.prefixURL, from: temp) }
        } else {
            await session.waitUntilIdle()
        }
        guard isCurrent(activity) else { return false }
        if executable.exists {
            show(Toast(symbol: "exclamationmark.triangle.fill", title: "\(game.name) is still installed", detail: "Its uninstaller was cancelled or left files behind.", tint: .orange), for: game.id)
            return false
        }
        return true
    }

    private func finishUninstalling(_ game: Game, activity: Activity, removing: Bool) {
        end(activity)
        let isRemoved = removing && remove(game)
        show(Toast(symbol: "trash.fill", title: "Uninstalled \(game.name)", detail: isRemoved ? nil : "Its settings and playtime stay in the library.", tint: .blue), for: isRemoved ? nil : game.id)
    }

    /// Backs up the saves, if wanted, and then removes the game. Returns false if it's still there.
    func remove(_ game: Game, backingUp: Bool) async -> Bool {
        guard backingUp else { return remove(game) }
        guard activeUser(of: game) == nil, let activity = begin(game.id, "Backing up saves…") else { return remove(game) }
        do {
            try await packSaves(of: game, reason: .beforeRemove)
        } catch {
            end(activity)
            report("Couldn't back up \(game.name)'s saves, so it wasn't removed", error)
            return false
        }
        guard isCurrent(activity) else { return false }
        end(activity)
        return remove(game)
    }
}
