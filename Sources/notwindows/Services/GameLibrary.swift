import AppKit
import Observation

enum RunState: Equatable {
    case idle
    case preparing(String)
    case running(since: Date)

    var isBusy: Bool { self != .idle }
    var isRunning: Bool { if case .running = self { true } else { false } }
}

struct WinetricksJob {
    enum Status: Equatable {
        case preparing, running, succeeded, cancelled
        case failed(Int32)
    }

    let verbs: [String]
    let log: URL
    var status: Status
    var process: Process?

    var isRunning: Bool { status == .preparing || status == .running }
}

struct AppAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor
@Observable
final class GameLibrary {
    private(set) var games: [Game] = []
    var states: [UUID: RunState] = [:]
    private(set) var icons: [UUID: NSImage] = [:]
    private(set) var palettes: [UUID: IconPalette] = [:]
    private(set) var backdrops: [UUID: NSImage] = [:]
    private(set) var toast: (toast: Toast, gameID: UUID?)?
    private(set) var candidates: [UUID: [ExecutableScanner.Candidate]] = [:]
    private(set) var winetricksJobs: [UUID: WinetricksJob] = [:]
    private(set) var compatReports: [UUID: CompatReport] = [:]
    var linkHandlers: [LinkHandler] = []
    var linkScanCache: [String: (stamp: Date, protocols: [RegisteredProtocol])] = [:]
    private(set) var compatLoading: Set<UUID> = []
    /// What each game's last log showed, read after it exits or when its page opens.
    private(set) var lastRunReports: [UUID: RunDiagnosis] = [:]
    private var stopRequests: Set<UUID> = []
    var compatSheetGameID: UUID?
    private var knownWinetricksVerbs: Set<String> = []

    /// Applies suggested settings (never installs) when a game is added.
    var autoApplyCompat = UserDefaults.standard.object(forKey: "autoApplyCompat") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoApplyCompat, forKey: "autoApplyCompat") }
    }
    var alert: AppAlert?

    let engines: EngineManager
    let runtime: RuntimeManager

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init(engines: EngineManager, runtime: RuntimeManager) {
        self.engines = engines
        self.runtime = runtime
        Paths.ensureDirectories()
        load()
        syncAllSteamLibraries(announce: false)
        refreshLinkHandlers()
        startSteamLibraryWatcher()
    }

    // MARK: Library

    func load() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: Paths.games, includingPropertiesForKeys: nil)) ?? []
        games = folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("game.json")) else { return nil }
            return try? Self.decoder.decode(Game.self, from: data)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        for game in games {
            if let image = NSImage(contentsOf: game.iconURL) {
                icons[game.id] = image
                palettes[game.id] = image.palette()
                backdrops[game.id] = image.backdrop()
            }
        }
    }

    func game(_ id: UUID?) -> Game? {
        guard let id else { return nil }
        return games.first { $0.id == id }
    }

    func state(of id: UUID) -> RunState { states[id] ?? .idle }

    func save(_ game: Game) {
        do {
            try FileManager.default.createDirectory(at: game.directory, withIntermediateDirectories: true)
            try Self.encoder.encode(game).write(to: game.manifestURL, options: .atomic)
        } catch {
            report("Couldn't save \(game.name)", error)
        }
        if let index = games.firstIndex(where: { $0.id == game.id }) {
            games[index] = game
        } else {
            games.append(game)
            games.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    func update(_ id: UUID, _ change: (inout Game) -> Void) {
        guard var game = game(id) else { return }
        change(&game)
        save(game)
    }

    func remove(_ game: Game) {
        if game.isSteamLauncher {
            for child in steamGames(of: game.id) { remove(child) }
        }
        do {
            try handOffPrefix(of: game)
        } catch {
            report("Couldn't keep \(game.name)'s prefix for the games that share it", error)
            return
        }
        do {
            try FileManager.default.trashItem(at: game.directory, resultingItemURL: nil)
        } catch {
            report("Couldn't move \(game.name) to the Trash", error)
            return
        }
        games.removeAll { $0.id == game.id }
        icons[game.id] = nil
        palettes[game.id] = nil
        backdrops[game.id] = nil
        states[game.id] = nil
    }

    func setIcon(_ image: NSImage?, for id: UUID) {
        guard let game = game(id) else { return }
        if let image, let png = image.pngData() {
            try? FileManager.default.createDirectory(at: game.directory, withIntermediateDirectories: true)
            try? png.write(to: game.iconURL)
            let stored = NSImage(data: png)
            icons[id] = stored
            palettes[id] = stored?.palette()
            backdrops[id] = stored?.backdrop()
        } else {
            try? FileManager.default.removeItem(at: game.iconURL)
            icons[id] = nil
            palettes[id] = nil
            backdrops[id] = nil
        }
    }

    func refreshIconFromExecutable(_ id: UUID) {
        guard let url = game(id)?.executableURL, let image = PEIconExtractor.image(fromExecutableAt: url) else { return }
        setIcon(image, for: id)
    }

    // MARK: Adding games

    @discardableResult
    func addGame(executable: URL, name: String? = nil, prefix: URL? = nil, engine: String? = nil) -> Game {
        var game = Game(name: name ?? Self.suggestedName(for: executable), executablePath: executable.path)
        game.engineName = engine
        if let prefix { shareGame(&game, prefix: prefix) }
        if WineRosetta.isLegacyWoW(executable) {
            game.settings.wineRosetta = true
            game.settings.direct3D9Backend = .d9vk
        }
        save(game)
        refreshIconFromExecutable(game.id)
        let id = game.id
        Task {
            // Smart Setup goes first, so a suggested engine (a 32-bit one, say) is in place when the prefix is made.
            await analyzeCompatibility(id, autoApply: autoApplyCompat)
            await prepare(id)
            syncSteamLibrary(id)
        }
        return game
    }

    @discardableResult
    func installGame(setup: URL, name: String, prefix: URL? = nil, engine: String? = nil) -> Game {
        var created = Game(name: name)
        created.engineName = engine
        if let prefix { shareGame(&created, prefix: prefix) }
        let game = created
        save(game)
        if let image = PEIconExtractor.image(fromExecutableAt: setup) { setIcon(image, for: game.id) }
        Task {
            guard await prepare(game.id), let session = session(for: game.id) else { return }
            states[game.id] = .preparing("Running installer…")
            let started = Date()
            do {
                _ = try await session.run(executable: setup, log: game.lastLogURL)
                // With another game running in the prefix the Wine server never goes idle, so trust the installer's
                // own process to last until it's done.
                if !prefixMates(of: game).contains(where: { state(of: $0.id).isBusy }) {
                    states[game.id] = .preparing("Waiting for installer to finish…")
                    await session.waitUntilIdle()
                }
            } catch {
                report("The installer couldn't start", error)
            }
            states[game.id] = .idle
            scanForExecutables(game.id, createdAfter: started)
            show(Toast(symbol: "checkmark.circle.fill", title: "Installer finished", detail: "Pick \(name)'s executable to finish adding it.", tint: .green), for: game.id)
        }
        return game
    }

    func importWrapper(_ app: URL) {
        do {
            let result = try WrapperImporter.importWrapper(at: app)
            save(result.game)
            if result.game.executableURL.map({ PEIconExtractor.image(fromExecutableAt: $0) }) != nil {
                refreshIconFromExecutable(result.game.id)
            } else if let icon = result.icon {
                setIcon(icon, for: result.game.id)
            }
            if result.game.executablePath.isEmpty { scanForExecutables(result.game.id) }
        } catch {
            report("Couldn't import \(app.lastPathComponent)", error)
        }
    }

    func scanForExecutables(_ id: UUID, createdAfter: Date? = nil) {
        guard let game = game(id) else { return }
        let driveC = game.driveC
        Task.detached(priority: .userInitiated) {
            let found = ExecutableScanner.scan(driveC, createdAfter: createdAfter)
            await MainActor.run { self.candidates[id] = found }
        }
    }

    func chooseExecutable(_ url: URL, for id: UUID) {
        update(id) { game in
            game.executablePath = url.path
            game.workingDirectory = nil
            // In a shared prefix, registry settings are keyed by executable name.
            if game.externalPrefixPath != nil { game.appliedRegistryFingerprint = nil }
            if game.name.isEmpty || game.name == "New Game" || url.lastPathComponent.lowercased() == "steam.exe" {
                game.name = Self.suggestedName(for: url)
            }
        }
        candidates[id] = nil
        if icons[id] == nil || PEIconExtractor.image(fromExecutableAt: url) != nil { refreshIconFromExecutable(id) }
        Task {
            await analyzeCompatibility(id, autoApply: autoApplyCompat)
            syncSteamLibrary(id)
        }
    }

    // MARK: Compatibility suggestions

    func installedWinetricksVerbs(_ id: UUID) -> Set<String> {
        guard let prefix = game(id)?.prefixURL else { return [] }
        return Set(WinetricksCatalog.installedVerbs(in: prefix))
    }

    func compatState(_ id: UUID) -> CompatState {
        let engine = game(id).flatMap { engines.engine(named: launcher(of: $0)?.engineName ?? $0.engineName) }
        // Wine treats the display with the menu bar as the primary one, and games go full screen there.
        return CompatState(installedVerbs: installedWinetricksVerbs(id), engineName: engine?.name,
                           installedEngines: engines.installed.map(\.name), screenSize: NSScreen.screens.first?.frame.size)
    }

    /// Whether a suggestion can be applied without asking: it's a setting, not an install, and it won't leave the
    /// game unable to start.
    func canApplyUnattended(_ action: CompatAction, to game: Game, state: CompatState) -> Bool {
        guard !action.needsInstall, action.isAvailable(state: state) else { return false }
        if case .engine(let choice) = action {
            // Steam games run on Steam's engine, and an existing prefix only runs on engines of its own architecture.
            guard !game.isSteamGame, let name = state.engine(for: choice), let engine = engines.engine(named: name) else { return false }
            if let is32Bit = game.isPrefix32Bit, is32Bit != engine.isWin32Only { return false }
        }
        return true
    }

    func analyzeCompatibility(_ id: UUID, match: CompatMatch? = nil, autoApply: Bool = false) async {
        guard game(id) != nil, !compatLoading.contains(id) else { return }
        compatLoading.insert(id)
        defer { compatLoading.remove(id) }

        if knownWinetricksVerbs.isEmpty, let script = try? await runtime.winetricksScript(),
           let text = try? String(contentsOf: script, encoding: .utf8) {
            knownWinetricksVerbs = Set(WinetricksCatalog.parse(text).map(\.name))
        }
        var applied = 0
        var report = CompatReport()
        // A second pass when the first switched executables, since the new one can need different fixes.
        for _ in 0..<2 {
            guard let game = game(id) else { return }
            report = await analyze(game, match: match)
            compatReports[id] = report
            guard autoApply else { return }
            let state = compatState(id)
            let settings = report.suggestions.filter {
                $0.recommended && !$0.action.isSatisfied(by: game, state: state) && canApplyUnattended($0.action, to: game, state: state)
            }
            if !settings.isEmpty { applyCompat(settings, to: id, reanalyze: false) }
            applied += settings.count
            if self.game(id)?.executablePath == game.executablePath { break }
        }

        guard let game = game(id) else { return }
        let toReview = report.suggestions.filter { $0.recommended && !$0.action.isSatisfied(by: game, state: compatState(id)) }.count
        var parts: [String] = []
        if applied > 0 { parts.append("applied \(applied) setting\(applied == 1 ? "" : "s")") }
        if toReview > 0 { parts.append("\(toReview) to review") }
        if let warning = report.warnings.first, report.executable?.antiCheat.isEmpty == false {
            show(Toast(symbol: "exclamationmark.shield.fill", title: "\(game.name): anti-cheat detected", detail: warning, tint: .orange), for: id)
        } else if !parts.isEmpty {
            let matched = report.match.map { " for \($0.title)" } ?? ""
            show(Toast(symbol: "sparkles", title: "Smart setup\(matched)", detail: parts.joined(separator: " · ").capitalizedFirst, tint: .purple), for: id)
        }
    }

    private func analyze(_ game: Game, match: CompatMatch?) async -> CompatReport {
        let steamMatch = game.steamAppID.map { CompatMatch(title: game.name, steamAppID: $0, umuID: nil, store: "steam") }
        let engine = engines.engine(named: launcher(of: game)?.engineName ?? game.engineName)
        // The game's own Steam client first, then any other in the library, which may know the app too.
        let clients = ([launcher(of: game)] + games.filter(\.isSteamLauncher)).compactMap { $0 }
        var seen = Set<String>()
        let appInfo = clients.compactMap { SteamAppInfo.file(inPrefix: $0.prefixURL) }.filter { seen.insert($0.path).inserted }
        return await CompatAdvisor.analyze(game: game, knownVerbs: knownWinetricksVerbs, preferredMatch: match ?? steamMatch,
                                           supportsRosettaX87: engine?.capabilities.rosettaX87 ?? true, appInfoFiles: appInfo)
    }

    /// Applies setting changes in one save and queues any winetricks installs.
    func applyCompat(_ suggestions: [CompatSuggestion], to id: UUID, reanalyze: Bool = true) {
        let state = compatState(id)
        let executable = game(id)?.executablePath
        let changes = suggestions.filter { !$0.action.needsInstall && $0.action.isAvailable(state: state) }
        if !changes.isEmpty {
            update(id) { game in
                for suggestion in changes { suggestion.action.apply(to: &game, state: state) }
            }
        }
        if changes.contains(where: { if case .iniSetting = $0.action { true } else { false } }) { applyIniEdits(id) }
        let verbs = suggestions.compactMap { suggestion -> String? in
            if case .winetricks(let verb) = suggestion.action { return verb } else { return nil }
        }
        if !verbs.isEmpty { startWinetricks(verbs, force: false, unattended: true, for: id) }
        if reanalyze, game(id)?.executablePath != executable {
            Task { await analyzeCompatibility(id, match: compatReports[id]?.match) }
        }
    }

    /// Writes the game's pending .ini changes into files that exist by now.
    func applyIniEdits(_ id: UUID) {
        guard let game = game(id), game.settings.iniEdits.contains(where: \.isPending) else { return }
        let state = compatState(id)
        var landed = Set<UUID>()
        let pending = game.settings.iniEdits.filter(\.isPending)
        let files = Dictionary(grouping: pending) { game.path(forWindowsPath: $0.setting.file) }
        for (file, edits) in files {
            guard let file else { continue }
            do {
                let values = edits.map { (section: $0.setting.section, key: $0.setting.key, value: state.expand($0.setting.value)) }
                if try IniEditor.apply(values, to: file) { landed.formUnion(edits.map(\.id)) }
            } catch {
                report("Couldn't change \(file.lastPathComponent)", error)
            }
        }
        guard !landed.isEmpty else { return }
        update(id) { game in
            for index in game.settings.iniEdits.indices where landed.contains(game.settings.iniEdits[index].id) {
                game.settings.iniEdits[index].isPending = false
            }
        }
    }

    nonisolated static func suggestedName(for executable: URL) -> String {
        let stem = executable.deletingPathExtension().lastPathComponent
        if stem.lowercased() == "steam" { return "Steam" }
        let generic = ["game", "launcher", "start", "play", "setup", "install", "main", "bin", "win64", "win32", "x64", "binaries"]
        var name = stem
        var folder = executable.deletingLastPathComponent()
        while generic.contains(where: { name.lowercased().hasPrefix($0) }) || generic.contains(name.lowercased()) {
            let candidate = folder.lastPathComponent
            guard !candidate.isEmpty, candidate != "/", candidate != "drive_c" else { break }
            name = candidate
            folder = folder.deletingLastPathComponent()
        }
        return name
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: #"(?i)[ -]?(win64[- ]shipping|setup|installer)$"#, with: "", options: .regularExpression)
    }

    // MARK: Running

    func session(for id: UUID) -> WineSession? {
        guard var game = game(id) else { return nil }
        if let launcher = launcher(of: game) {
            // Steam games run alongside the client, so they must use its Wine engine, prefix and sync mode.
            game.engineName = launcher.engineName
            game.externalPrefixPath = launcher.prefixURL.path
            game.settings.msync = launcher.settings.msync
            game.settings.esync = launcher.settings.esync
        } else if let partner = prefixMates(of: game).first(where: { state(of: $0.id).isBusy }) {
            game.engineName = partner.engineName
            game.settings.msync = partner.settings.msync
            game.settings.esync = partner.settings.esync
        }
        guard let runtime = runtime.current else {
            alert = AppAlert(title: "Runtime not installed", message: "Install the Sikarugir runtime from Settings › Runtime before running games.")
            return nil
        }
        guard let engine = engines.engine(named: game.engineName) else {
            let message = game.engineName.map { "The engine “\($0)” isn't installed. Pick another one in the game's settings or install it from Settings › Engines." }
                ?? "Install a Wine engine from Settings › Engines before running games."
            alert = AppAlert(title: "No Wine engine", message: message)
            return nil
        }
        guard self.runtime.isRosettaInstalled else {
            alert = AppAlert(title: "Rosetta is required", message: "Wine engines are Intel builds. Install Rosetta by running:\n\nsoftwareupdate --install-rosetta --agree-to-license")
            return nil
        }
        var session = WineSession(game: game, engine: engine, runtime: runtime)
        session.scopesRegistryToApp = game.isSteamGame || (game.externalPrefixPath != nil && !prefixMates(of: game).isEmpty)
        return session
    }

    /// Creates the prefix and syncs registry-backed settings. Returns false if something failed.
    @discardableResult
    func prepare(_ id: UUID) async -> Bool {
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
        let previous = state(of: id)
        defer { states[id] = previous }

        do {
            if !session.game.isPrefixInitialized {
                states[id] = .preparing("Setting up Windows…")
                try? FileManager.default.removeItem(at: session.game.lastLogURL)
                try await session.initializePrefix(log: session.game.lastLogURL)
            }
            // Keep WineDbg from blocking prefix shutdown on an unhandled background-thread fault.
            try await session.disableCrashDialogIfNeeded(log: session.game.lastLogURL)
            let fingerprint = session.game.settings.registryFingerprint
            // A game still waiting for its executable has no name to scope settings to, and writing them prefix-wide
            // would overwrite the other games' settings.
            let canApply = !session.scopesRegistryToApp || session.game.executableURL != nil
            if canApply, session.game.appliedRegistryFingerprint != fingerprint || session.game.appliedRegistryEngine != session.engine.name {
                states[id] = .preparing("Applying settings…")
                try await session.applyRegistry(log: session.game.lastLogURL)
                update(id) {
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

    func play(_ id: UUID) {
        guard state(of: id) == .idle, let game = game(id) else { return }
        guard let executable = game.executableURL, executable.exists else {
            alert = AppAlert(title: "Executable not found", message: "Choose the game's executable in its General settings.")
            return
        }
        states[id] = .preparing(game.isSteamGame ? "Starting Steam…" : "Starting…")
        Task { await launch(id) }
    }

    /// Launches a game whose state is already `.preparing`. Returns false if it couldn't start.
    @discardableResult
    func launch(_ id: UUID, extraArguments: String = "") async -> Bool {
        guard let game = game(id), let executable = game.executableURL else {
            states[id] = .idle
            return false
        }
        if game.isSteamGame {
            guard await ensureSteamRunning(for: game) else {
                states[id] = .idle
                return false
            }
            writeSteamAppIDFile(for: game)
            states[id] = .preparing("Starting…")
        }
        guard await prepare(id), var session = session(for: id) else {
            states[id] = .idle
            return false
        }
        if session.game.isSteamGame { await applySteamInstallScript(for: session.game, session: session) }
        applyIniEdits(id)
        if session.game.settings.rosettaX87 && session.engine.capabilities.rosettaX87 {
            do {
                try RosettaX87.prepare(session.engine)
                session.x87Loader = try RosettaX87.install()
            } catch {
                states[id] = .idle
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
            states[id] = .idle
            report("Couldn't set up winerosetta", error)
            return false
        }

        let started = Date()
        let arguments = [session.game.arguments, extraArguments].filter { !$0.isEmpty }.joined(separator: " ")
        do {
            _ = try session.launch(executable: executable, arguments: arguments,
                                   directory: session.game.resolvedWorkingDirectory, log: log) { status in
                Task { @MainActor in
                    if let game = self.game(id), game.isSteamGame || !self.prefixMates(of: game).isEmpty {
                        if let fragment = self.processFragment(for: game) { await self.waitForExit(matching: fragment) }
                    } else {
                        await session.waitUntilIdle()
                    }
                    self.finishRun(id, started: started, status: status)
                }
            }
            stopRequests.remove(id)
            states[id] = .running(since: started)
            update(id) { $0.lastPlayedAt = started }
            show(Toast(symbol: "play.fill", title: "Launching \(game.name)", detail: game.settings.direct3DBackend.title), for: id)
            return true
        } catch {
            states[id] = .idle
            report("Couldn't launch \(game.name)", error)
            return false
        }
    }

    private func finishRun(_ id: UUID, started: Date, status: Int32) {
        guard state(of: id).isRunning else { return }
        states[id] = .idle
        let elapsed = Date().timeIntervalSince(started)
        recordSession(PlaySession(start: started, duration: elapsed, exitCode: status, wasStopped: stopRequests.remove(id) != nil), for: id)
    }

    func recordSession(_ session: PlaySession, for id: UUID) {
        let elapsed = session.duration
        update(id) { game in
            game.totalPlaytime += elapsed
            game.lastSession = session
            if session.isLong { game.knownGood = KnownGoodSetup(game: game, session: session) }
        }
        refreshLinkHandlers()
        if let game = game(id), game.isSteamLauncher {
            syncSteamLibrary(id)
            return
        }
        Task {
            await diagnoseLastRun(id)
            guard let game = game(id) else { return }
            let fixes = lastRunReports[id]?.suggestions.count ?? 0
            if session.isQuickCrash {
                let detail = fixes > 0 ? "Found \(fixes) possible fix\(fixes == 1 ? "" : "es") in the log" : "See the General tab for what the log shows"
                show(Toast(symbol: "exclamationmark.triangle.fill", title: "\(game.name) quit after \(Int(elapsed.rounded())) s", detail: detail, tint: .orange), for: id)
            } else {
                let played = elapsed < 60 ? "a quick session" : Format.playtime(elapsed)
                show(Toast(symbol: "flag.checkered", title: "Finished \(game.name)", detail: "Played \(played) · \(Format.playtime(game.totalPlaytime)) total"), for: id)
            }
        }
    }

    /// Reads the game's last log for errors that point at a fix.
    func diagnoseLastRun(_ id: UUID) async {
        guard let game = game(id) else { return }
        let log = game.lastLogURL
        let sizes = Self.displaySizes()
        let diagnosis = await Task.detached(priority: .utility) {
            LogDiagnostics.readLog(log).map { LogDiagnostics.diagnose($0, game: game, displaySizes: sizes) } ?? RunDiagnosis()
        }.value
        lastRunReports[id] = diagnosis
    }

    /// The main display's modes in points, its current one first and then largest first: what Wine offers games
    /// with Retina mode off.
    static func displaySizes() -> [CGSize] {
        let modes = (CGDisplayCopyAllDisplayModes(CGMainDisplayID(), nil) as? [CGDisplayMode]) ?? []
        let current = CGDisplayCopyDisplayMode(CGMainDisplayID()).map { [CGSize(width: $0.width, height: $0.height)] } ?? []
        var seen = Set<String>()
        return (current + modes.map { CGSize(width: $0.width, height: $0.height) }.sorted { $0.width * $0.height > $1.width * $1.height })
            .filter { seen.insert("\($0.width)x\($0.height)").inserted }
    }

    /// Smart Setup's suggestions together with those from the last run, which come first. Errors in the log of a
    /// run that didn't crash are worth a look but not a nudge.
    func suggestions(for id: UUID) -> [CompatSuggestion] {
        let crashed = game(id)?.lastSession?.isQuickCrash == true
        let fromLog = (lastRunReports[id]?.suggestions ?? []).map {
            crashed ? $0 : CompatSuggestion(action: $0.action, reason: $0.reason, source: $0.source, recommended: false)
        }
        var report = CompatReport()
        report.suggestions = fromLog + (compatReports[id]?.suggestions ?? [])
        report.deduplicate()
        return report.suggestions
    }

    func restoreKnownGood(_ id: UUID) {
        update(id) { game in game.knownGood?.restore(to: &game) }
        applyIniEdits(id)
    }

    func stop(_ id: UUID) {
        stopRequests.insert(id)
        if let game = game(id), game.isSteamGame || prefixMates(of: game).contains(where: { state(of: $0.id).isBusy }) {
            killProcesses(of: game)
            return
        }
        guard let session = session(for: id) else { return }
        Task { await session.killAll() }
    }

    func stopAll() {
        for (id, state) in states where state.isBusy { stop(id) }
    }

    var runningCount: Int { states.values.filter(\.isRunning).count }

    func open(_ tool: WineTool, for id: UUID) {
        Task {
            guard await prepare(id), let session = session(for: id) else { return }
            do { try session.open(tool, log: session.game.logsDirectory.appendingPathComponent("tools.log")) }
            catch { report("Couldn't open \(tool.title)", error) }
        }
    }

    /// Runs a one-off program (patch, installer, mod tool) inside the game's prefix.
    func runInPrefix(_ executable: URL, for id: UUID) {
        Task {
            guard await prepare(id), let session = session(for: id) else { return }
            states[id] = .preparing("Running \(executable.lastPathComponent)…")
            _ = try? await session.run(executable: executable, log: session.game.logsDirectory.appendingPathComponent("tools.log"))
            await session.waitUntilIdle()
            states[id] = .idle
        }
    }

    func startWinetricks(_ verbs: [String], force: Bool, unattended: Bool, for id: UUID) {
        guard !verbs.isEmpty, winetricksJobs[id]?.isRunning != true else { return }
        let log = game(id)?.logsDirectory.appendingPathComponent("winetricks.log")
            ?? Paths.tools.appendingPathComponent("winetricks.log")
        try? FileManager.default.removeItem(at: log)
        winetricksJobs[id] = WinetricksJob(verbs: verbs, log: log, status: .preparing)

        Task {
            guard await prepare(id), let session = session(for: id) else {
                winetricksJobs[id]?.status = .failed(-1)
                return
            }
            let previous = state(of: id)
            states[id] = .preparing("Winetricks: \(verbs.joined(separator: " "))…")
            do {
                let script = try await runtime.winetricksScript()
                let process = try session.startWinetricks(script: script, verbs: verbs, force: force, unattended: unattended, log: log) { status in
                    Task { @MainActor in
                        await session.waitUntilIdle()
                        self.finishWinetricks(id, status: status, restoring: previous)
                    }
                }
                winetricksJobs[id]?.process = process
                winetricksJobs[id]?.status = .running
            } catch {
                winetricksJobs[id]?.status = .failed(-1)
                states[id] = previous
                report("Winetricks failed", error)
            }
        }
    }

    private func finishWinetricks(_ id: UUID, status: Int32, restoring previous: RunState) {
        guard var job = winetricksJobs[id] else { return }
        // Verbs like dotnet48 switch the prefix's Windows version; re-apply the game's own settings on next launch.
        update(id) { $0.appliedRegistryFingerprint = nil }
        if job.status != .cancelled { job.status = status == 0 ? .succeeded : .failed(status) }
        job.process = nil
        winetricksJobs[id] = job
        if state(of: id).isRunning == false { states[id] = previous.isRunning ? .idle : previous }
        let name = game(id)?.name ?? "game"
        switch job.status {
        case .succeeded:
            show(Toast(symbol: "checkmark.circle.fill", title: "Winetricks finished", detail: "Installed \(job.verbs.joined(separator: ", ")) into \(name)", tint: .green), for: id)
        case .failed(let code):
            show(Toast(symbol: "exclamationmark.triangle.fill", title: "Winetricks failed", detail: "Exit status \(code). Check the log for details.", tint: .orange), for: id)
        default:
            break
        }
    }

    /// Stops a running winetricks job, including any installer it spawned inside the prefix.
    func cancelWinetricks(_ id: UUID) {
        guard let job = winetricksJobs[id], job.isRunning else { return }
        winetricksJobs[id]?.status = .cancelled
        job.process?.terminate()
        if let session = session(for: id) { Task { await session.killAll() } }
    }

    func clearWinetricksJob(_ id: UUID) {
        if winetricksJobs[id]?.isRunning != true { winetricksJobs[id] = nil }
    }

    /// Wipes and recreates a managed prefix. Installed games inside it are lost.
    func resetPrefix(_ id: UUID) {
        guard let game = game(id), game.externalPrefixPath == nil else { return }
        Task {
            if let session = session(for: id) { await session.killAll() }
            try? FileManager.default.trashItem(at: game.prefixURL, resultingItemURL: nil)
            update(id) { $0.appliedRegistryFingerprint = nil }
            await prepare(id)
        }
    }

    private func writeLogHeader(_ session: WineSession, to log: URL) {
        let env = session.environment
        let keys = env.keys.sorted().filter { !["HOME", "USER", "LOGNAME", "TMPDIR", "SHELL", "SSH_AUTH_SOCK", "__CF_USER_TEXT_ENCODING"].contains($0) }
        var header = "notwindows launch \(ISO8601DateFormatter().string(from: Date()))\n"
        header += "Game: \(session.game.name)\nEngine: \(session.engine.name)\nRuntime: \(session.runtime.name)\n"
        header += "Executable: \(session.game.executablePath) \(session.game.arguments)\n\n"
        header += keys.map { "\($0)=\(env[$0] ?? "")" }.joined(separator: "\n") + "\n\n"
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? header.write(to: log, atomically: true, encoding: .utf8)
    }

    func show(_ toast: Toast, for id: UUID? = nil) {
        self.toast = (toast, id)
        Task {
            try? await Task.sleep(for: .seconds(3.2))
            if self.toast?.toast.id == toast.id { self.toast = nil }
        }
    }

    func report(_ title: String, _ error: Error) {
        alert = AppAlert(title: title, message: error.localizedDescription)
    }
}
