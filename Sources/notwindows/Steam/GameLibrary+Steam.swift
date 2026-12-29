import AppKit

extension GameLibrary {
    func launcher(of game: Game) -> Game? { game.launcherID.flatMap { self.game($0) } }

    func steamGames(of launcherID: UUID) -> [Game] {
        games.filter { $0.launcherID == launcherID }
    }

    // MARK: Library sync

    /// Mirrors the games Windows Steam has installed into library entries that share Steam's prefix.
    func syncSteamLibrary(_ launcherID: UUID, announce: Bool = true) {
        guard let launcher = game(launcherID), launcher.isSteamLauncher else { return }
        let prefix = launcher.prefixURL
        let current = Dictionary(steamGames(of: launcherID).compactMap { game in game.steamAppID.map { ($0, game) } }) { first, _ in first }
        Task.detached(priority: .utility) {
            // Without Steam's folder, as on a drive that isn't connected, there's nothing to conclude.
            guard SteamLibraryScanner.steamRoot(in: prefix) != nil else { return }
            let known = SteamLibraryScanner.knownAppIDs(in: prefix)
            let apps = SteamLibraryScanner.installedApps(in: prefix)
            // Looking for an executable means searching the game's folder, so only for games that have none.
            let wanted = Set(apps.map(\.appID)).filter { current[$0]?.executableURL?.exists != true }
            let appInfo = SteamAppInfo.apps(wanted, inPrefix: prefix)
            let executables = apps.map { app -> (SteamInstalledApp, URL?) in
                guard wanted.contains(app.appID) else { return (app, nil) }
                return (app, SteamLibraryScanner.officialExecutable(of: app, appInfo: appInfo[app.appID])
                    ?? SteamLibraryScanner.mainExecutable(in: app.installDirectory, name: app.name))
            }
            await MainActor.run { self.applySteamScan(executables, knownAppIDs: known, launcherID: launcherID, announce: announce) }
        }
    }

    /// Adds newly installed games and marks the ones Steam no longer lists. `scan` has an executable for games that need
    /// one. Nothing is ever deleted here: an update, a manifest being rewritten or an unplugged drive all look like a
    /// missing game for a while.
    func applySteamScan(_ scan: [(SteamInstalledApp, URL?)], knownAppIDs: Set<Int>, launcherID: UUID, announce: Bool) {
        guard let launcher = game(launcherID) else { return }
        let existing = steamGames(of: launcherID)
        var added: [Game] = []
        var returned: [Game] = []

        for (app, executable) in scan {
            if var current = existing.first(where: { $0.steamAppID == app.appID }) {
                let previous = current
                current.installDirectory = app.installDirectory.path
                if current.executableURL?.exists != true, let executable { current.executablePath = executable.path }
                if current != previous { save(current) }
                continue
            }
            guard app.isFullyInstalled else { continue }
            var game = Game(name: app.name, executablePath: executable?.path ?? "")
            game.launcherID = launcherID
            game.steamAppID = app.appID
            game.installDirectory = app.installDirectory.path
            game.externalPrefixPath = launcher.prefixURL.path
            game.settings = startingSettings(for: game)
            save(game)
            if executable != nil { refreshIconFromExecutable(game.id) }
            added.append(game)
        }

        var removed: [Game] = []
        for game in existing {
            guard let appID = game.steamAppID else { continue }
            if knownAppIDs.contains(appID) {
                guard game.libraryStatus == .uninstalled else { continue }
                update(game.id) {
                    $0.libraryStatus = .shown
                    // Installed again, so its first-time setup is due again.
                    $0.appliedInstallScript = nil
                }
                returned.append(game)
            } else if game.libraryStatus == .shown, !state(of: game.id).isBusy {
                update(game.id) { $0.libraryStatus = .uninstalled }
                removed.append(game)
            }
        }

        let new = added + returned
        if announce && !(new.isEmpty && removed.isEmpty) {
            var parts: [String] = []
            if !new.isEmpty { parts.append("Added \(new.map(\.name).prefix(3).joined(separator: ", "))\(new.count > 3 ? " and \(new.count - 3) more" : "")") }
            if !removed.isEmpty { parts.append("\(removed.count) no longer installed, settings and playtime kept") }
            show(Toast(symbol: "cloud.fill", title: "Steam library updated", detail: parts.joined(separator: " · ").capitalizedFirst, tint: .blue), for: new.count == 1 ? new[0].id : nil)
        }
        if !new.isEmpty { findCovers(for: new.map(\.id)) }
        for game in added where game.executableURL != nil {
            Task { await analyzeCompatibility(game.id, autoApply: autoApplyCompat) }
        }
    }

    /// Takes a game off the library's lists or puts it back, keeping its settings and playtime.
    func setHidden(_ hidden: Bool, for id: UUID) {
        update(id) { $0.libraryStatus = hidden ? .hidden : .shown }
    }

    func syncAllSteamLibraries(announce: Bool = true) {
        for launcher in games where launcher.isSteamLauncher {
            syncSteamLibrary(launcher.id, announce: announce)
        }
    }

    // MARK: Watching for changes

    /// Picks up games installed or removed in Steam, and links programs register, while notwindows is open.
    func startWatching() {
        updateFolderWatchers()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkForChanges() }
            }
        }
        // Not every drive reports changes, network ones for example, so coming back to notwindows looks too.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkForChanges() }
        }
    }

    private func checkForChanges() {
        syncAllSteamLibraries()
        refreshLinkHandlers()
        updateFolderWatchers()
    }

    /// Watches the folders the library's games and Steam's drives are in now. Steam keeps a manifest per game in its
    /// steamapps folders, and Wine replaces the registry files in the prefix folder when they change.
    func updateFolderWatchers() {
        watcherUpdate?.cancel()
        watcherUpdate = Task {
            // Saves come in bursts.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let prefixes = Dictionary(grouping: games.filter { !$0.isSteamGame }) { Self.key($0.prefixURL) }.compactMapValues { $0.first?.prefixURL }
            let launchers = games.filter(\.isSteamLauncher).map { (id: $0.id, prefix: $0.prefixURL) }
            let libraries = await Task.detached(priority: .utility) {
                launchers.flatMap { launcher in
                    (SteamLibraryScanner.steamRoot(in: launcher.prefix).map { SteamLibraryScanner.libraryFolders(steamRoot: $0, prefix: launcher.prefix) } ?? [])
                        .filter(\.isDirectoryURL).map { (folder: $0, launcher: launcher.id) }
                }
            }.value
            guard !Task.isCancelled else { return }
            var wanted = Set<String>()
            @MainActor func watch(_ folder: URL, ignoring: [String], onChange: @escaping @MainActor (GameLibrary) -> Void) {
                let path = folder.path
                guard wanted.insert(path).inserted, folderWatchers[path] == nil else { return }
                folderWatchers[path] = FolderWatcher(folder, ignoring: ignoring) { [weak library = self] in
                    MainActor.assumeIsolated { if let library { onChange(library) } }
                }
            }
            for prefix in prefixes.values where prefix.exists {
                watch(prefix, ignoring: ["drive_c", "dosdevices"]) { $0.refreshLinkHandlers() }
            }
            for (folder, launcher) in libraries {
                watch(folder, ignoring: ["common", "downloading", "shadercache", "temp", "workshop"]) {
                    $0.syncSteamLibrary(launcher)
                    $0.updateFolderWatchers()
                }
            }
            for path in folderWatchers.keys where !wanted.contains(path) { folderWatchers[path] = nil }
        }
    }

    // MARK: Launching

    /// Starts Steam in the background if it isn't running, and waits for the client to sign in. Steam's DRM and
    /// Steamworks refuse to start a game ("Application load error 5:0000065434") before that; from a cold start it
    /// takes 5–30 seconds. Returns false when the game shouldn't start after all.
    func ensureSteamRunning(for game: Game, run: Activity) async -> Bool {
        guard let launcher = launcher(of: game) else {
            alert = AppAlert(title: "Steam not found", message: "This game's Steam entry was removed from the library.")
            return false
        }
        alert = nil
        // Steam gets a launch of its own, so cancelling the game leaves it alone.
        if state(of: launcher.id) == .idle { startLaunch(launcher.id, hidden: true) }
        progress(run, "Waiting for Steam…")

        var deadline = Date().addingTimeInterval(steamSignInTimeout)
        var nextQuery = Date.distantPast
        var wasRunning = false
        while Date() < deadline {
            guard isCurrent(run) else { return false }
            switch state(of: launcher.id) {
            case .idle:
                // A launch that failed has already said why.
                if alert == nil { reportSteamClosed(before: game) }
                return false
            case .preparing:
                // Setting up its prefix doesn't count towards signing in.
                deadline = Date().addingTimeInterval(steamSignInTimeout)
            case .running(let since):
                let prefix = launcher.prefixURL
                let status = await Task.detached { SteamSignIn.status(since: since, prefix: prefix) }.value
                if status == true { return isCurrent(run) && stillRunning(launcher, before: game) }
                // Offline mode never logs on, and a long-running client's log may have moved on. The registry knows
                // then, but asking it starts a Wine program, so a client that has just started gets a moment first.
                if !wasRunning {
                    wasRunning = true
                    nextQuery = Date().addingTimeInterval(-since.timeIntervalSinceNow < 15 ? 5 : 0)
                }
                if Date() >= nextQuery, let session = session(for: launcher.id) {
                    let user = await session.registryValue(key: #"HKCU\Software\Valve\Steam\ActiveProcess"#, name: "ActiveUser")
                    if let user, let id = UInt64(user.replacingOccurrences(of: "0x", with: ""), radix: 16), id != 0 {
                        return isCurrent(run) && stillRunning(launcher, before: game)
                    }
                    nextQuery = Date().addingTimeInterval(5)
                }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard isCurrent(run) else { return false }
        alert = AppAlert(title: "Steam isn't signed in",
                         message: "\(game.name) needs Steam to be signed in. Open Steam from its page, sign in, then press Play again.")
        return false
    }

    /// The sign-in checks take a moment, in which Steam can be stopped.
    private func stillRunning(_ launcher: Game, before game: Game) -> Bool {
        if state(of: launcher.id).isRunning { return true }
        reportSteamClosed(before: game)
        return false
    }

    func reportSteamClosed(before game: Game) {
        alert = AppAlert(title: "Steam was closed", message: "\(game.name) needs Steam to start.")
    }

    /// Whether Steam is running without a window on screen. One the player just started gets a moment to open its window,
    /// and one that is closing or has closed isn't hidden.
    func isSteamHidden(_ launcherID: UUID) async -> Bool {
        guard state(of: launcherID).isRunning, !stopRequests.contains(launcherID), let heartbeat = heartbeats[launcherID],
              heartbeat.startedHidden == true || heartbeat.start.timeIntervalSinceNow < -20,
              let launcher = game(launcherID) else { return false }
        let steam = await steamProcesses(launcher)
        return !steam.isEmpty && SteamWindow.owner(among: steam) == nil
    }

    private func steamProcesses(_ launcher: Game) async -> Set<Int32> {
        guard let folder = processTarget(for: launcher) else { return [] }
        // The games are inside Steam's folder, but their windows aren't Steam's.
        let games = folder.appendingPathComponent("steamapps", isDirectory: true)
        return Set(await WineProcesses.running(in: launcher.prefixURL, from: folder).filter { !$0.runs(from: games) }.map(\.pid))
    }

    /// Brings up the client's window.
    func showSteamWindow(_ launcherID: UUID) {
        guard state(of: launcherID).isRunning, let launcher = game(launcherID) else { return }
        do { try openInSteam("steam://open/main", launcher: launcher) } catch { return report("Couldn't open Steam", error) }
        Task {
            // macOS opens it behind notwindows' own window, unless notwindows lets it go in front.
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, NSApp.isActive {
                if let owner = SteamWindow.owner(among: await steamProcesses(launcher)) {
                    NSRunningApplication(processIdentifier: owner)?.activate(from: .current)
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    /// Hands a link to the running client. Returns whether there was one to hand it to.
    @discardableResult
    func openInSteam(_ link: String, launcher: Game) throws -> Bool {
        guard let session = session(for: launcher.id), let steam = launcher.executableURL else { return false }
        try ProcessRunner.start(session.engine.loader, [steam.path, link], environment: session.environment,
                                directory: steam.deletingLastPathComponent(), log: launcher.toolsLogURL)
        return true
    }

    /// Forgets the user a killed Steam left signed in, so only this run's sign-in counts.
    func clearStaleSteamSignIn(_ session: WineSession) async {
        let prefix = session.game.prefixURL
        let isStale = await Task.detached { SteamSignIn.hasStaleUser(prefix: prefix) }.value
        // A client already running here, started some other way, really is signed in.
        guard isStale, let steam = session.game.executableURL,
              await WineProcesses.running(in: prefix, from: steam).isEmpty else { return }
        try? await session.importRegistry(SteamSignIn.clearedUser, log: session.game.toolsLogURL)
    }

    /// Does what Steam does before it first starts a game: its installscript.vdf's registry keys and redistributables.
    /// Bethesda's launchers, for one, say the game isn't installed without the key.
    func applySteamInstallScript(for game: Game, session: WineSession, run: Activity) async {
        let appInfo = await Task.detached { game.steamAppID.flatMap { SteamAppInfo.apps([$0], inPrefix: game.prefixURL)[$0] } }.value
        guard isCurrent(run), let folder = game.installDirectory.map({ URL(fileURLWithPath: $0, isDirectory: true) }),
              let file = appInfo.flatMap(SteamAppInfo.installScript).flatMap(game.installFile) ?? SteamInstallScript.find(in: folder),
              let text = try? String(contentsOf: file, encoding: .utf8),
              let windowsFolder = SteamLibraryScanner.windowsPath(of: folder, prefix: game.prefixURL) else { return }
        let script = SteamInstallScript(text, installDirectory: folder, windowsInstallDirectory: windowsFolder,
                                        wow64: game.isPrefix32Bit != true)
        let fingerprint = script.fingerprint(prefix: game.prefixURL)
        guard fingerprint == nil || self.game(game.id)?.appliedInstallScript != fingerprint else { return }
        let log = game.logsDirectory.appendingPathComponent("installscript.log")
        try? FileManager.default.createDirectory(at: game.logsDirectory, withIntermediateDirectories: true)
        var succeeded = true
        if !script.registryDocument.isEmpty {
            do {
                try await session.importRegistry(script.registryDocument, log: log)
            } catch {
                succeeded = false
                report("Couldn't apply \(game.name)'s Steam setup", error)
            }
        }
        for process in script.processes {
            guard isCurrent(run) else { return }
            if await session.registryValue(key: process.hasRunKey, name: process.name) == "0x1" { continue }
            progress(run, "Running first-time setup…")
            for command in process.commands where isCurrent(run) && FileManager.default.fileExists(atPath: command.executable) {
                _ = try? await session.run(executable: URL(fileURLWithPath: command.executable), arguments: command.arguments, log: log)
            }
            guard isCurrent(run) else { return }
            do { try await session.importRegistry(SteamInstallScript.doneDocument(for: process), log: log) } catch { succeeded = false }
        }
        if succeeded { update(game.id) { $0.appliedInstallScript = fingerprint } }
    }

    func writeSteamAppIDFile(for game: Game) {
        guard let appID = game.steamAppID, let directory = game.executableURL?.deletingLastPathComponent() else { return }
        let file = directory.appendingPathComponent("steam_appid.txt")
        if !file.exists { try? "\(appID)\n".write(to: file, atomically: true, encoding: .utf8) }
    }
}
