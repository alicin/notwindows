import AppKit

/// A claim on a game's state. Launches, installers, tools and Winetricks overlap, so only the activity that holds the
/// claim may change the state; one that lost it, because the player pressed Stop, finds out and gives up.
struct Activity: Equatable {
    let gameID: UUID
    private let token = UUID()

    init(gameID: UUID) { self.gameID = gameID }
}

/// Work on a prefix that everyone who needs it waits for, rather than doing it twice.
struct Preparation {
    let gameID: UUID
    let task: Task<Bool, Never>
    var message: String?
    var followers: [Activity]
}

/// Written while a game runs, so its playtime survives notwindows quitting or crashing.
struct SessionHeartbeat: Codable {
    var start: Date
    var lastSeen: Date
    /// The Mac's awake time at both moments, which leaves out sleep. Missing in files from older versions.
    var awakeAtStart: TimeInterval?
    var awakeLastSeen: TimeInterval?
    /// The settings the game was launched with.
    var setup: KnownGoodSetup?
    /// Whether it was launched with its frame rate in the log.
    var logsFrames: Bool?
    /// Whether it's a Steam that was started for one of its games, without its window.
    var startedHidden: Bool?
    /// What was measured so far.
    var performance: PerformanceRecord?

    static func starting(at start: Date, setup: KnownGoodSetup?, logsFrames: Bool = false, startedHidden: Bool = false) -> SessionHeartbeat {
        let awake = ProcessInfo.processInfo.systemUptime
        return SessionHeartbeat(start: start, lastSeen: start, awakeAtStart: awake, awakeLastSeen: awake, setup: setup, logsFrames: logsFrames,
                                startedHidden: startedHidden)
    }

    mutating func beat() {
        lastSeen = Date()
        awakeLastSeen = ProcessInfo.processInfo.systemUptime
    }

    var played: TimeInterval {
        if let awakeAtStart, let awakeLastSeen { return max(0, awakeLastSeen - awakeAtStart) }
        return max(0, lastSeen.timeIntervalSince(start))
    }
}

extension Game {
    var heartbeatURL: URL { directory.appendingPathComponent("session.json") }
}

extension GameLibrary {
    // MARK: Who owns a game's state

    /// Claims an idle game's state. Nil when something else already has it.
    func begin(_ id: UUID, _ message: String) -> Activity? {
        guard state(of: id) == .idle, game(id) != nil else { return nil }
        let activity = Activity(gameID: id)
        activities[id] = activity
        states[id] = .preparing(message)
        return activity
    }

    func isCurrent(_ activity: Activity) -> Bool { activities[activity.gameID] == activity }

    func progress(_ activity: Activity?, _ message: String) {
        guard let activity, isCurrent(activity), !state(of: activity.gameID).isRunning else { return }
        states[activity.gameID] = .preparing(message)
    }

    func end(_ activity: Activity?) {
        guard let activity, isCurrent(activity) else { return }
        activities[activity.gameID] = nil
        activityTasks[activity.gameID] = nil
        states[activity.gameID] = .idle
    }

    /// Whether anything is using what goes away with the game, so it may not be moved or deleted. Returns who. Others in
    /// the prefix only matter when the prefix is the game's own; one that borrows it leaves it as it is.
    func activeUser(of game: Game) -> Game? {
        let ownsPrefix = game.externalPrefixPath == nil
        let users = [game] + (ownsPrefix ? prefixMates(of: game) : []) + (game.isSteamLauncher ? steamGames(of: game.id) : [])
        if let busy = users.first(where: isBusy) { return busy }
        guard let preparation = preparations[Self.key(game.prefixURL)],
              ownsPrefix || users.contains(where: { $0.id == preparation.gameID }) else { return nil }
        return self.game(preparation.gameID) ?? game
    }

    /// Says to stop `user` before the player can `action` the game.
    func reportInUse(_ game: Game, by user: Game, before action: String) {
        alert = AppAlert(title: "\(game.name) is in use", message: "Stop \(user.name) first, then \(action) \(user.id == game.id ? "it" : game.name).")
    }

    /// Whether the game is running, or something is being done to it.
    private func isBusy(_ game: Game) -> Bool { state(of: game.id).isBusy || winetricksJobs[game.id]?.isRunning == true }

    // MARK: Preparing

    /// Creates the prefix and syncs registry-backed settings. Returns false if something failed. Runs once per prefix
    /// at a time; `activity`'s state shows the progress, whoever started the work.
    @discardableResult
    func prepare(_ id: UUID, for activity: Activity? = nil) async -> Bool {
        while true {
            guard let game = game(id) else { return false }
            let key = Self.key(game.prefixURL)
            guard let current = preparations[key] else { break }
            if let activity {
                preparations[key]?.followers.append(activity)
                if let message = current.message { progress(activity, message) }
            }
            let succeeded = await current.task.value
            if let activity, !isCurrent(activity) { return false }
            // The one that failed has already said why. After a success, go round again: this game's settings may
            // differ from the ones just written.
            if current.gameID == id {
                guard succeeded, let game = self.game(id) else { return false }
                if game.appliedRegistryFingerprint == game.settings.registryFingerprint { return true }
            }
        }
        guard let session = session(for: id) else { return false }
        if let is32Bit = session.game.isPrefix32Bit, is32Bit != session.engine.isWin32Only {
            let engine = session.engine.displayName
            alert = AppAlert(
                title: "\(session.game.name)'s prefix doesn't fit its engine",
                message: is32Bit
                    ? "The prefix is 32-bit, which \(engine) can't run. Pick a 32-bit engine, or reset the prefix in Advanced settings."
                    : "\(engine) only runs 32-bit programs, but the prefix is 64-bit. Reset the prefix in Advanced settings to make a 32-bit one, or pick another engine."
            )
            return false
        }
        let key = Self.key(session.game.prefixURL)
        let task = Task {
            let succeeded = await performPreparation(session, key: key)
            preparations[key] = nil
            return succeeded
        }
        preparations[key] = Preparation(gameID: id, task: task, followers: activity.map { [$0] } ?? [])
        return await task.value
    }

    private func performPreparation(_ session: WineSession, key: String) async -> Bool {
        func say(_ message: String) {
            preparations[key]?.message = message
            for follower in preparations[key]?.followers ?? [] { progress(follower, message) }
        }
        do {
            if !session.game.isPrefixInitialized {
                say("Setting up Windows…")
                try? FileManager.default.removeItem(at: session.game.lastLogURL)
                try await session.initializePrefix(log: session.game.lastLogURL)
            }
            let fingerprint = session.game.settings.registryFingerprint
            // A game still waiting for its executable has no name to scope settings to, and writing them prefix-wide
            // would overwrite the other games' settings.
            let canApply = !session.scopesRegistryToApp || session.game.executableURL != nil
            if canApply, session.game.appliedRegistryFingerprint != fingerprint || session.game.appliedRegistryEngine != session.engine.name {
                say("Applying settings…")
                try await session.applyRegistry(log: session.game.lastLogURL)
                update(session.game.id) {
                    $0.appliedRegistryFingerprint = fingerprint
                    $0.appliedRegistryEngine = session.engine.name
                }
            }
            return true
        } catch {
            report("Couldn't prepare \(session.game.name)", error)
            return false
        }
    }

    /// Gets a newly added game's prefix ready ahead of its first launch.
    func prepareInBackground(_ id: UUID) async {
        guard let activity = begin(id, "Preparing…") else { return }
        await prepare(id, for: activity)
        end(activity)
    }

    // MARK: Launching

    func play(_ id: UUID) {
        guard state(of: id) == .idle, let game = game(id) else { return }
        guard let executable = game.executableURL, executable.exists else {
            alert = AppAlert(title: "Executable not found", message: "Choose the game's executable in its General settings.")
            return
        }
        startLaunch(id, message: game.isSteamGame ? "Starting Steam…" : "Starting…")
    }

    /// `hidden` starts Steam without its window.
    func startLaunch(_ id: UUID, message: String = "Starting…", hidden: Bool = false) {
        guard let run = begin(id, message) else { return }
        flushEdits()
        activityTasks[id] = Task {
            if await !launch(run, hidden: hidden) { end(run) }
        }
    }

    /// Takes a claimed game from preparing to running. Returns false if it couldn't start or was stopped on the way.
    private func launch(_ run: Activity, hidden: Bool) async -> Bool {
        let id = run.gameID
        guard let game = game(id), let executable = game.executableURL else { return false }
        if game.isSteamGame {
            guard await ensureSteamRunning(for: game, run: run) else { return false }
            writeSteamAppIDFile(for: game)
            progress(run, "Starting…")
        }
        guard await prepare(id, for: run), isCurrent(run), var session = session(for: id) else { return false }
        // Settings can be changed while the game runs, so what it was launched with is noted here.
        let setup = self.game(id).map(KnownGoodSetup.init)
        if session.game.isSteamGame {
            await applySteamInstallScript(for: session.game, session: session, run: run)
            guard isCurrent(run) else { return false }
        }
        if game.isSteamLauncher {
            await clearStaleSteamSignIn(session)
            guard isCurrent(run) else { return false }
        }
        applyIniEdits(id)
        if session.game.settings.rosettaX87 && session.engine.capabilities.rosettaX87 {
            do {
                try RosettaX87.prepare(session.engine)
                session.x87Loader = try RosettaX87.install()
            } catch {
                report("Couldn't set up rosettax87", error)
                return false
            }
        }
        let log = session.game.lastLogURL
        try? FileManager.default.removeItem(at: log)
        writeLogHeader(session, to: log)
        for folder in ["dxmt", "dxvk"] {
            try? FileManager.default.createDirectory(at: session.game.cacheDirectory.appendingPathComponent(folder), withIntermediateDirectories: true)
        }

        do {
            try WineRosetta.sync(
                directory: executable.deletingLastPathComponent(),
                enabled: session.game.settings.wineRosetta,
                dll: WineRosetta.bundledDLL,
                d9vk: session.game.settings.direct3D9Backend == .d9vk ? WineRosetta.d9vkDLL(in: session.runtime, settings: session.game.settings) : nil
            )
        } catch {
            report("Couldn't set up winerosetta", error)
            return false
        }

        // Preparing can take a while, and without Steam the game would only complain and close.
        if game.isSteamGame, let launcher = launcher(of: game), !state(of: launcher.id).isRunning {
            reportSteamClosed(before: game)
            return false
        }

        let started = Date()
        // In front, because everything after Steam's -applaunch goes to the game.
        let arguments = [hidden ? "-silent" : "", session.game.arguments].filter { !$0.isEmpty }.joined(separator: " ")
        do {
            let waiting = session
            _ = try session.launch(executable: executable, arguments: arguments,
                                   directory: session.game.resolvedWorkingDirectory, log: log) { status in
                Task { @MainActor in
                    await self.waitForGameToExit(id, session: waiting)
                    self.finishRun(run, status: status)
                }
            }
            markRunning(run, .starting(at: started, setup: setup, logsFrames: session.logsFrames, startedHidden: hidden))
            update(id) { $0.lastPlayedAt = started }
            show(Toast(symbol: "play.fill", title: "Launching \(game.name)", detail: game.settings.direct3DBackend.title), for: id)
            return true
        } catch {
            report("Couldn't launch \(game.name)", error)
            return false
        }
    }

    private func markRunning(_ run: Activity, _ heartbeat: SessionHeartbeat) {
        stopRequests.remove(run.gameID)
        heartbeats[run.gameID] = heartbeat
        states[run.gameID] = .running(since: heartbeat.start)
        saveHeartbeat(run.gameID)
        startMeasuring(run)
        activityTasks[run.gameID] = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(30))
                guard let self, self.isCurrent(run), !Task.isCancelled else { return }
                self.saveHeartbeat(run.gameID)
            }
        }
    }

    /// Whether other programs can keep the prefix's Wine server alive, so it can't tell when this game is done.
    func sharesServer(_ game: Game) -> Bool { game.isSteamGame || !prefixMates(of: game).isEmpty }

    private func waitForGameToExit(_ id: UUID, session: WineSession) async {
        if let game = game(id), sharesServer(game) {
            if let target = processTarget(for: game) { await waitForExit(in: game.prefixURL, from: target) }
        } else {
            await session.waitUntilIdle()
        }
    }

    private func finishRun(_ run: Activity, status: Int32?) {
        guard isCurrent(run), state(of: run.gameID).isRunning, var heartbeat = heartbeats.removeValue(forKey: run.gameID) else { return }
        heartbeat.beat()
        activityTasks[run.gameID]?.cancel()
        stopMeasuring(run.gameID)
        end(run)
        recordSession(PlaySession(start: heartbeat.start, duration: heartbeat.played, exitCode: status,
                                  wasStopped: stopRequests.remove(run.gameID) != nil), heartbeat: heartbeat, for: run.gameID)
    }

    // MARK: Stopping

    /// Cancels a launch, or quits a running game: it's asked to close first and killed after `closeGracePeriod`. With
    /// `force`, or on a second press, it's killed at once.
    func stop(_ id: UUID, force: Bool = false) {
        guard let game = game(id) else { return }
        if winetricksJobs[id]?.isRunning == true { cancelWinetricks(id) }

        var run = activities[id]
        if case .preparing = state(of: id) {
            activityTasks[id]?.cancel()
            end(run)
            run = nil
            // Interrupting this would leave a half-made prefix. It finishes on its own and a later launch picks it up.
            if preparations[Self.key(game.prefixURL)] != nil { return }
        }
        let isRepeated = run != nil && !stopRequests.insert(id).inserted
        if game.isSteamLauncher {
            // Its games go down with it, which isn't a crash.
            for child in steamGames(of: id) where state(of: child.id).isRunning { stopRequests.insert(child.id) }
        }
        let othersRunning = game.isSteamGame || prefixMates(of: game).contains { state(of: $0.id).isBusy }
        let canRequestClose = canRequestClose(game)
        guard let session = session(for: id) else { return }
        Task {
            if let run, !force, !isRepeated, canRequestClose {
                session.requestClose()
                await waitForClose(run, game: game)
                guard isCurrent(run) else { return }
            }
            if othersRunning {
                await killProcesses(of: game)
            } else {
                await session.killAll()
            }
            // The regular check takes seconds, to be sure a game isn't just restarting itself. Here it was told to stop.
            if let run, sharesServer(game), let target = processTarget(for: game),
               await WineProcesses.running(in: game.prefixURL, from: target).isEmpty {
                finishRun(run, status: nil)
            }
        }
    }

    /// Programs are asked to close by file name, which would also reach another running game whose file has the same one.
    private func canRequestClose(_ game: Game) -> Bool {
        guard !game.isSteamLauncher, let name = game.executableURL?.lastPathComponent else { return true }
        let prefix = Self.key(game.prefixURL)
        return !games.contains {
            $0.id != game.id && state(of: $0.id).isRunning && Self.key($0.prefixURL) == prefix
                && $0.executableURL?.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    private func waitForClose(_ run: Activity, game: Game) async {
        let deadline = Date().addingTimeInterval(closeGracePeriod)
        let target = processTarget(for: game)
        while Date() < deadline, isCurrent(run) {
            if await WineProcesses.running(in: game.prefixURL, from: target).isEmpty { return }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    func stopAll() {
        for (id, state) in states where state.isBusy { stop(id) }
    }

    var runningCount: Int { states.values.filter(\.isRunning).count }

    // MARK: Quitting and coming back

    /// Games that are running or being worked on, for the question ⌘Q asks.
    var busyGames: [Game] { games.filter(isBusy) }

    /// Stops everything and waits for the sessions to be recorded, for a limited time.
    func stopAllBeforeQuitting() async {
        for game in busyGames { stop(game.id) }
        let deadline = Date().addingTimeInterval(closeGracePeriod + 10)
        while !busyGames.isEmpty, Date() < deadline { try? await Task.sleep(for: .milliseconds(200)) }
        saveHeartbeats()
    }

    func saveHeartbeats() {
        for (id, state) in states where state.isRunning { saveHeartbeat(id) }
    }

    private func saveHeartbeat(_ id: UUID) {
        heartbeats[id]?.beat()
        guard let game = game(id), let heartbeat = heartbeats[id], let data = try? JSONEncoder().encode(heartbeat) else { return }
        try? data.write(to: game.heartbeatURL, options: .atomic)
    }

    /// Picks up games left running by a previous notwindows, and records the sessions of those that ended meanwhile.
    func resumeSessions() async {
        for game in games {
            guard let data = try? Data(contentsOf: game.heartbeatURL),
                  let heartbeat = try? JSONDecoder().decode(SessionHeartbeat.self, from: data) else { continue }
            let target = sharesServer(game) ? processTarget(for: game) : nil
            let isRunning = await !WineProcesses.running(in: game.prefixURL, from: target).isEmpty
            // Looking took a moment, in which the game can have been started or its session recorded.
            guard state(of: game.id) == .idle, game.heartbeatURL.exists else { continue }
            if isRunning, let run = begin(game.id, "Running…") {
                markRunning(run, heartbeat)
                Task {
                    await waitForExit(in: game.prefixURL, from: target)
                    finishRun(run, status: nil)
                }
            } else {
                // How it ended is unknown, and so is anything after the last time it was seen.
                recordSession(PlaySession(start: heartbeat.start, duration: heartbeat.played, exitCode: nil),
                              heartbeat: heartbeat, for: game.id, announce: false)
            }
        }
    }

    // MARK: Tools and installers

    func open(_ tool: WineTool, for id: UUID) {
        let activity = begin(id, "Preparing…")
        Task {
            defer { end(activity) }
            guard await prepare(id, for: activity), activity.map(isCurrent) ?? true, let session = session(for: id) else { return }
            do { try session.open(tool, log: session.game.toolsLogURL) }
            catch { report("Couldn't open \(tool.title)", error) }
        }
    }

    /// Runs a one-off program (patch, installer, mod tool) inside the game's prefix. The game's state shows it unless
    /// the game is already running.
    func runInPrefix(_ executable: URL, for id: UUID) {
        let activity = begin(id, "Preparing…")
        Task {
            defer { end(activity) }
            guard await prepare(id, for: activity), activity.map(isCurrent) ?? true, let session = session(for: id) else { return }
            progress(activity, "Running \(executable.lastPathComponent)…")
            _ = try? await session.run(executable: executable, log: session.game.toolsLogURL)
            if let activity, isCurrent(activity), !sharesServer(session.game) { await session.waitUntilIdle() }
        }
    }

    /// Runs a new game's installer, then looks for what it installed.
    func runInstaller(_ setup: URL, for id: UUID) {
        guard let activity = begin(id, "Preparing…") else { return }
        Notifications.prepare()
        activityTasks[id] = Task {
            defer { end(activity) }
            guard await prepare(id, for: activity), isCurrent(activity), let session = session(for: id) else { return }
            progress(activity, "Running installer…")
            let started = Date()
            let status: Int32
            do {
                status = try await session.run(executable: setup, log: session.game.lastLogURL)
                // With another game running in the prefix the Wine server never goes idle, so trust the installer's
                // own process to last until it's done.
                if isCurrent(activity), !prefixMates(of: session.game).contains(where: { state(of: $0.id).isBusy }) {
                    progress(activity, "Waiting for installer to finish…")
                    await session.waitUntilIdle()
                }
            } catch {
                report("The installer couldn't start", error)
                return
            }
            scanForExecutables(id, createdAfter: started)
            guard isCurrent(activity) else { return }
            guard Self.installerSucceeded(status) else {
                Notifications.finished("The installer reported a problem", session.game.name, since: started)
                show(Toast(symbol: "exclamationmark.triangle.fill", title: "The installer reported a problem",
                           detail: "Exit status \(status). If the game was installed anyway, pick its executable.", tint: .orange), for: id)
                return
            }
            Notifications.finished("\(session.game.name) is installed", "Pick its executable to finish adding it.", since: started)
            show(Toast(symbol: "checkmark.circle.fill", title: "Installer finished", detail: "Pick \(session.game.name)'s executable to finish adding it.", tint: .green), for: id)
        }
    }

    /// Windows Installer also succeeds with 3010 and 1641, which ask for a restart. macOS only passes on the low byte.
    nonisolated static func installerSucceeded(_ status: Int32) -> Bool { [0, 3010 & 0xff, 1641 & 0xff].contains(status) }

    // MARK: Winetricks

    func startWinetricks(_ verbs: [String], force: Bool, unattended: Bool, for id: UUID) {
        guard !verbs.isEmpty, winetricksJobs[id]?.isRunning != true else { return }
        let log = game(id)?.logsDirectory.appendingPathComponent("winetricks.log")
            ?? Paths.tools.appendingPathComponent("winetricks.log")
        try? FileManager.default.removeItem(at: log)
        let job = WinetricksJob(verbs: verbs, log: log, status: .preparing)
        winetricksJobs[id] = job
        let activity = begin(id, "Preparing…")
        Notifications.prepare()

        Task {
            // Cancelling replaces the status, and a new job can have started since.
            @MainActor func isWanted() -> Bool { winetricksJobs[id]?.id == job.id && winetricksJobs[id]?.status == .preparing }
            @MainActor func fail() {
                if isWanted() { winetricksJobs[id]?.status = .failed(-1) }
                end(activity)
            }
            guard await prepare(id, for: activity), isWanted(), let session = session(for: id) else { return fail() }
            progress(activity, "Winetricks: \(verbs.joined(separator: " "))…")
            do {
                let script = try await runtime.winetricksScript()
                guard isWanted() else { return fail() }
                let process = try session.startWinetricks(script: script, verbs: verbs, force: force, unattended: unattended, log: log) { status in
                    Task { @MainActor in
                        // A running game keeps the Wine server busy; the script itself lasts until it's done.
                        if activity != nil { await session.waitUntilIdle() }
                        self.finishWinetricks(job, for: id, status: status, activity: activity)
                    }
                }
                winetricksJobs[id]?.process = process
                winetricksJobs[id]?.status = .running
            } catch {
                fail()
                report("Winetricks failed", error)
            }
        }
    }

    private func finishWinetricks(_ started: WinetricksJob, for id: UUID, status: Int32, activity: Activity?) {
        end(activity)
        guard var job = winetricksJobs[id], job.id == started.id else { return }
        // Verbs like dotnet48 switch the prefix's Windows version; re-apply the game's own settings on next launch.
        update(id) { $0.appliedRegistryFingerprint = nil }
        if job.status != .cancelled { job.status = status == 0 ? .succeeded : .failed(status) }
        job.process = nil
        winetricksJobs[id] = job
        let name = game(id)?.name ?? "game"
        switch job.status {
        case .succeeded:
            Notifications.finished("Winetricks finished", "Installed \(job.verbs.joined(separator: ", ")) into \(name).", since: job.started)
            show(Toast(symbol: "checkmark.circle.fill", title: "Winetricks finished", detail: "Installed \(job.verbs.joined(separator: ", ")) into \(name)", tint: .green), for: id)
        case .failed(let code):
            Notifications.finished("Winetricks failed", name, since: job.started)
            show(Toast(symbol: "exclamationmark.triangle.fill", title: "Winetricks failed", detail: "Exit status \(code). Check the log for details.", tint: .orange), for: id)
        default:
            break
        }
    }

    /// Stops a winetricks job, including any installer it spawned inside the prefix.
    func cancelWinetricks(_ id: UUID) {
        guard let job = winetricksJobs[id], job.isRunning, let game = game(id) else { return }
        winetricksJobs[id]?.status = .cancelled
        guard job.status == .running else { return }
        job.process?.terminate()
        // Ending the whole prefix would take a running game with it.
        let others = [game] + prefixMates(of: game) + (game.isSteamLauncher ? steamGames(of: id) : [])
        if game.isSteamGame || others.contains(where: { state(of: $0.id).isRunning }) { return }
        if let session = session(for: id) { Task { await session.killAll() } }
    }

    func clearWinetricksJob(_ id: UUID) {
        if winetricksJobs[id]?.isRunning != true { winetricksJobs[id] = nil }
    }

    // MARK: Resetting

    /// Wipes and recreates a managed prefix. Installed games inside it are lost.
    func resetPrefix(_ id: UUID, backingUp: Bool = false) {
        guard let game = game(id), game.externalPrefixPath == nil else { return }
        if let user = activeUser(of: game) {
            alert = AppAlert(title: "The prefix is in use", message: "Stop \(user.name) first, then reset the prefix.")
            return
        }
        guard let activity = begin(id, "Resetting…") else { return }
        Task {
            defer { end(activity) }
            if backingUp {
                do {
                    progress(activity, "Backing up saves…")
                    try await packSaves(of: game, reason: .beforeReset)
                    progress(activity, "Resetting…")
                } catch {
                    report("Couldn't back up \(game.name)'s saves, so the prefix wasn't reset", error)
                    return
                }
                guard isCurrent(activity) else { return }
                if let mate = prefixMates(of: game).first(where: { state(of: $0.id).isBusy }) {
                    alert = AppAlert(title: "The prefix is in use", message: "Stop \(mate.name) first, then reset the prefix.")
                    return
                }
            }
            if game.prefixURL.exists {
                if let session = session(for: id) { await session.killAll() }
                do {
                    try moveToTrash(game.prefixURL)
                } catch {
                    report("Couldn't move \(game.name)'s prefix to the Trash", error)
                    return
                }
            }
            update(id) { $0.appliedRegistryFingerprint = nil }
            await prepare(id, for: activity)
        }
    }

    private func writeLogHeader(_ session: WineSession, to log: URL) {
        let env = session.launchEnvironment
        let keys = env.keys.sorted().filter { !["HOME", "USER", "LOGNAME", "TMPDIR", "SHELL", "SSH_AUTH_SOCK", "__CF_USER_TEXT_ENCODING"].contains($0) }
        var header = "notwindows launch \(ISO8601DateFormatter().string(from: Date()))\n"
        header += "Game: \(session.game.name)\nEngine: \(session.engine.name)\nRuntime: \(session.runtime.name)\n"
        header += "Executable: \(session.game.executablePath) \(session.game.arguments)\n\n"
        header += keys.map { "\($0)=\(env[$0] ?? "")" }.joined(separator: "\n") + "\n\n"
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? header.write(to: log, atomically: true, encoding: .utf8)
    }
}
