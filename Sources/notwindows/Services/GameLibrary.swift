import AppKit
import Observation

enum RunState: Equatable {
    case idle
    case preparing(String)
    case running(since: Date)

    var isBusy: Bool { self != .idle }
    var isRunning: Bool { if case .running = self { true } else { false } }
}

struct WinetricksJob: Identifiable {
    enum Status: Equatable {
        case preparing, running, succeeded, cancelled
        case failed(Int32)
    }

    let id = UUID()
    let verbs: [String]
    let log: URL
    let started = Date()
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
    var covers: [UUID: NSImage] = [:]
    @ObservationIgnored var coverTask: Task<Void, Never>?
    private(set) var toast: (toast: Toast, gameID: UUID?)?
    private(set) var candidates: [UUID: [ExecutableScanner.Candidate]] = [:]
    var winetricksJobs: [UUID: WinetricksJob] = [:]
    private(set) var compatReports: [UUID: CompatReport] = [:]
    var linkHandlers: [LinkHandler] = []
    var linkScanCache: [String: (stamp: Date, protocols: [RegisteredProtocol])] = [:]
    private(set) var compatLoading: Set<UUID> = []
    /// What each game's last log showed, read after it exits or when its page opens.
    private(set) var lastRunReports: [UUID: RunDiagnosis] = [:]
    var stopRequests: Set<UUID> = []
    /// Who owns each busy game's state, and the task doing the work. See GameLibrary+Running.
    @ObservationIgnored var activities: [UUID: Activity] = [:]
    @ObservationIgnored var activityTasks: [UUID: Task<Void, Never>] = [:]
    /// The sessions of running games.
    @ObservationIgnored var heartbeats: [UUID: SessionHeartbeat] = [:]
    /// The figures of running games that are measured. See GameLibrary+Performance.
    var performance: [UUID: LivePerformance] = [:]
    @ObservationIgnored var measuring: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var measuringInterval: TimeInterval = 2
    /// Whether a game is being looked at, which tests can't arrange.
    @ObservationIgnored var isInFront: (Game) -> Bool = { WineProcesses.isInFront($0.prefixURL) }
    @ObservationIgnored var isDisplayAsleep = { CGDisplayIsAsleep(CGMainDisplayID()) != 0 }
    /// Prefixes being set up, by path.
    @ObservationIgnored var preparations: [String: Preparation] = [:]
    /// How long a game waits for Steam to sign in.
    @ObservationIgnored var steamSignInTimeout: TimeInterval = 90
    /// How long a game gets to close by itself before Stop kills it.
    @ObservationIgnored var closeGracePeriod: TimeInterval = 5
    /// Settings from someone else waiting to be reviewed.
    var pendingImport: PendingImport?
    /// The way back from imported or reset settings, until notwindows quits.
    var settingsUndo: [UUID: SettingsUndo] = [:]
    var appRelease: AppRelease?
    /// What new games start with, when the player has chosen it.
    var defaultSettings: GameSettings?
    /// Picks up games left running, right after notwindows opens.
    @ObservationIgnored private(set) var resumeTask: Task<Void, Never>?
    var dismissedUpdates: Set<String> = []
    @ObservationIgnored private var toastQueue: [(toast: Toast, gameID: UUID?)] = []
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var pendingWrites: [UUID: Task<Void, Never>] = [:]
    /// Reads the artwork after the library loads.
    @ObservationIgnored private(set) var artworkTask: Task<Void, Never>?
    /// Watches the folders that tell when Steam's games or a prefix's registry change, by path.
    @ObservationIgnored var folderWatchers: [String: FolderWatcher] = [:]
    @ObservationIgnored var watcherUpdate: Task<Void, Never>?
    @ObservationIgnored var linkRefresh: Task<Void, Never>?
    @ObservationIgnored var linkRefreshIsQueued = false
    var compatSheetGameID: UUID?
    private var knownWinetricksVerbs: Set<String> = []

    /// Applies suggested settings (never installs) when a game is added.
    var autoApplyCompat = UserDefaults.standard.object(forKey: "autoApplyCompat") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoApplyCompat, forKey: "autoApplyCompat") }
    }
    /// Fetches covers Steam's own client doesn't have from its store.
    var downloadsCovers = UserDefaults.standard.object(forKey: "downloadsCovers") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(downloadsCovers, forKey: "downloadsCovers")
            if downloadsCovers, !oldValue { findCovers() }
        }
    }
    /// Tests put things elsewhere.
    @ObservationIgnored var moveToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    /// Asks PCGamingWiki where a game keeps its saves. Tests turn it off.
    @ObservationIgnored var usesWiki = true
    var alert: AppAlert?

    let engines: EngineManager
    let runtime: RuntimeManager

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init(engines: EngineManager, runtime: RuntimeManager) {
        self.engines = engines
        self.runtime = runtime
        Paths.ensureDirectories()
        defaultSettings = Self.readDefaultSettings()
        load()
        syncAllSteamLibraries(announce: false)
        refreshLinkHandlers()
        startWatching()
        resumeTask = Task { await resumeSessions() }
    }

    // MARK: Library

    func load() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: Paths.games, includingPropertiesForKeys: nil)) ?? []
        var unreadable: [String] = []
        games = folders.compactMap { folder in
            let manifest = folder.appendingPathComponent("game.json")
            guard manifest.exists else { return nil }
            do {
                return try Self.decoder.decode(Game.self, from: Data(contentsOf: manifest))
            } catch {
                unreadable.append(manifest.path)
                return nil
            }
        }
        sortGames()
        if !unreadable.isEmpty {
            alert = AppAlert(title: unreadable.count == 1 ? "A game couldn't be loaded" : "\(unreadable.count) games couldn't be loaded",
                             message: "These files are damaged or can't be opened. Nothing was changed or deleted:\n\n"
                                + unreadable.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n"))
        }
        artworkTask = Task {
            await loadArtwork()
            findCovers()
        }
    }

    /// Reads every game's artwork off the main thread, so the window doesn't wait for it.
    private func loadArtwork() async {
        let games = games
        let batch = 24
        for start in stride(from: 0, to: games.count, by: batch) {
            let part = games[start..<min(start + batch, games.count)]
            let loaded = await withTaskGroup(of: (UUID, Artwork?).self) { group in
                for game in part { group.addTask(priority: .userInitiated) { (game.id, Artwork.load(for: game)) } }
                return await group.reduce(into: [UUID: Artwork]()) { $0[$1.0] = $1.1 }
            }
            // An icon set in the meantime is newer than the one read here, and a game can have been removed.
            show(loaded.filter { icons[$0.key] == nil && self.game($0.key) != nil })
        }
    }

    /// Puts artwork on screen in one change per kind, however many games it's for.
    private func show(_ artwork: [UUID: Artwork]) {
        guard !artwork.isEmpty else { return }
        icons.merge(artwork.compactMapValues(\.icon)) { $1 }
        covers.merge(artwork.compactMapValues(\.cover)) { $1 }
        palettes.merge(artwork.compactMapValues(\.palette)) { $1 }
        backdrops.merge(artwork.compactMapValues(\.backdrop)) { $1 }
    }

    func replaceArtwork(_ artwork: Artwork, for id: UUID) { show([id: artwork]) }

    func game(_ id: UUID?) -> Game? {
        guard let id else { return nil }
        return games.first { $0.id == id }
    }

    /// The games to list: those the player hasn't hidden and Steam still has.
    var shownGames: [Game] { games.filter { $0.libraryStatus == .shown } }

    /// The games that can be played again, the last one first.
    var recentGames: [Game] {
        shownGames.filter { $0.lastPlayedAt != nil && !$0.executablePath.isEmpty }.sorted { $0.lastPlayedAt! > $1.lastPlayedAt! }
    }

    func state(of id: UUID) -> RunState { states[id] ?? .idle }

    func save(_ game: Game) {
        store(game)
        write(game)
        updateFolderWatchers()
    }

    /// Changes a game in memory at once and on disk shortly after, for settings that change with every keystroke.
    func edit(_ id: UUID, _ change: (inout Game) -> Void) {
        guard let old = game(id) else { return }
        var game = old
        change(&game)
        guard game != old else { return }
        store(game)
        pendingWrites[id]?.cancel()
        pendingWrites[id] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, let game = self.game(id) else { return }
            self.write(game)
        }
    }

    /// Writes edits that are still waiting, before something reads them or notwindows quits.
    func flushEdits() {
        for id in pendingWrites.keys {
            if let game = game(id) { write(game) }
        }
    }

    private func write(_ game: Game) {
        pendingWrites.removeValue(forKey: game.id)?.cancel()
        do {
            try FileManager.default.createDirectory(at: game.directory, withIntermediateDirectories: true)
            try Self.encoder.encode(game).write(to: game.manifestURL, options: .atomic)
        } catch {
            report("Couldn't save \(game.name)", error)
        }
    }

    private func store(_ game: Game) {
        if let index = games.firstIndex(where: { $0.id == game.id }) {
            let isRenamed = games[index].name != game.name
            games[index] = game
            if isRenamed { sortGames() }
        } else {
            games.append(game)
            sortGames()
        }
    }

    private func sortGames() {
        games.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The engine the game runs on, which for Steam's games is Steam's. Nil when it isn't installed.
    func engine(of game: Game) -> Engine? { engines.engine(named: (launcher(of: game) ?? game).engineName) }

    /// The games `engine` runs, including those that follow the default engine or their launcher's.
    func games(using engine: Engine) -> [Game] { games.filter { self.engine(of: $0)?.name == engine.name } }

    func update(_ id: UUID, _ change: (inout Game) -> Void) {
        guard var game = game(id) else { return }
        change(&game)
        save(game)
    }

    /// Moves the game's folder, with its prefix unless others use it, to the Trash. Returns false if it's still there.
    @discardableResult
    func remove(_ game: Game) -> Bool {
        if let user = activeUser(of: game) {
            reportInUse(game, by: user, before: "remove")
            return false
        }
        if game.isSteamLauncher {
            for child in steamGames(of: game.id) where !remove(child) { return false }
        }
        flushEdits()
        do {
            try handOffPrefix(of: game)
        } catch {
            report("Couldn't keep \(game.name)'s prefix for the games that share it", error)
            return false
        }
        do {
            try moveToTrash(game.directory)
        } catch {
            report("Couldn't move \(game.name) to the Trash", error)
            return false
        }
        games.removeAll { $0.id == game.id }
        icons[game.id] = nil
        covers[game.id] = nil
        palettes[game.id] = nil
        backdrops[game.id] = nil
        states[game.id] = nil
        updateFolderWatchers()
        return true
    }

    func setIcon(_ image: NSImage?, for id: UUID) {
        guard let game = game(id) else { return }
        if let image, let png = image.pngData() {
            try? FileManager.default.createDirectory(at: game.directory, withIntermediateDirectories: true)
            try? png.write(to: game.iconURL)
            icons[id] = NSImage(data: png)
            let icon = icons[id]
            Task {
                // Works out the colours and backdrop, and keeps them for next time.
                guard let artwork = await Task.detached(priority: .userInitiated, operation: { Artwork.load(for: game) }).value,
                      icons[id] === icon else { return }
                show([id: artwork])
            }
        } else {
            try? FileManager.default.removeItem(at: game.iconURL)
            try? FileManager.default.removeItem(at: game.artworkCacheURL)
            icons[id] = nil
            if covers[id] == nil {
                palettes[id] = nil
                backdrops[id] = nil
            }
        }
    }

    /// Takes the icon out of a program, the game's own unless told otherwise, in the background: some are gigabytes
    /// and on slow drives. `fallback` is used when it has none; otherwise the icon stays as it is.
    func refreshIconFromExecutable(_ id: UUID, from program: URL? = nil, fallback: NSImage? = nil) {
        guard let url = program ?? game(id)?.executableURL else {
            if let fallback { setIcon(fallback, for: id) }
            return
        }
        Task {
            let found = await Task.detached(priority: .userInitiated) { PEIconExtractor.icoData(fromExecutableAt: url) }.value
            // Meanwhile another executable can have been chosen.
            guard program != nil || game(id)?.executableURL == url else { return }
            let image = found.flatMap { NSImage(data: $0) }
            if let image = image?.isValid == true ? image : fallback { setIcon(image, for: id) }
        }
    }

    // MARK: Adding games

    @discardableResult
    func addGame(executable: URL, name: String? = nil, prefix: URL? = nil, engine: String? = nil) -> Game {
        var game = Game(name: name ?? Self.suggestedName(for: executable), executablePath: executable.path)
        game.engineName = engine
        if let prefix { shareGame(&game, prefix: prefix) }
        game.settings = startingSettings(for: game)
        save(game)
        refreshIconFromExecutable(game.id)
        let id = game.id
        Task {
            // Smart Setup goes first, so a suggested engine (a 32-bit one, say) is in place when the prefix is made.
            await analyzeCompatibility(id, autoApply: autoApplyCompat)
            await prepareInBackground(id)
            syncSteamLibrary(id)
        }
        return game
    }

    @discardableResult
    func installGame(setup: URL, name: String, prefix: URL? = nil, engine: String? = nil) -> Game {
        var created = Game(name: name)
        created.engineName = engine
        if let prefix { shareGame(&created, prefix: prefix) }
        created.settings = startingSettings(for: created)
        let game = created
        save(game)
        refreshIconFromExecutable(game.id, from: setup)
        runInstaller(setup, for: game.id)
        return game
    }

    func importWrapper(_ app: URL) {
        do {
            let result = try WrapperImporter.importWrapper(at: app)
            save(result.game)
            refreshIconFromExecutable(result.game.id, fallback: result.icon)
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
        refreshIconFromExecutable(id)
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
        let engine = game(id).flatMap(engine)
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
            findCovers(for: [id])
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
        // The game's own Steam client first, then any other in the library, which may know the app too.
        let clients = ([launcher(of: game)] + games.filter(\.isSteamLauncher)).compactMap { $0 }
        var seen = Set<String>()
        let prefixes = clients.map(\.prefixURL).filter { seen.insert($0.path).inserted }
        return await CompatAdvisor.analyze(game: game, knownVerbs: knownWinetricksVerbs, preferredMatch: match ?? steamMatch,
                                           supportsRosettaX87: engine(of: game)?.capabilities.rosettaX87 ?? true, steamPrefixes: prefixes)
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
            guard let file, edits.allSatisfy({ ImportSafety.allows($0.setting) }) else { continue }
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

    nonisolated private static let genericWords: Set<String> = [
        "game", "launcher", "launch", "start", "protected", "play", "setup", "install", "installer", "main", "bin", "binaries", "win", "x", "shipping", "client",
    ]
    nonisolated private static let sharedFolderNames: Set<String> = [
        "drive_c", "games", "downloads", "desktop", "documents", "applications", "program files", "program files (x86)", "common", "users", "volumes",
    ]

    /// Whether a name is made up only of words like "game", "launcher" and "x64", so it doesn't name the game.
    nonisolated private static func isGenericName(_ name: String) -> Bool {
        let words = name.replacingOccurrences(of: #"([a-z])([A-Z])"#, with: "$1 $2", options: .regularExpression)
            .lowercased().split { !$0.isLetter }.map(String.init)
        return words.allSatisfy(genericWords.contains)
    }

    nonisolated static func suggestedName(for executable: URL) -> String {
        let stem = executable.deletingPathExtension().lastPathComponent
        if stem.lowercased() == "steam" { return "Steam" }
        var name = stem
        var folder = executable.deletingLastPathComponent()
        while isGenericName(name) {
            let candidate = folder.lastPathComponent
            // Past the game's own folders there are only shared ones, whose names say nothing about it.
            guard !candidate.isEmpty, candidate != "/", folder.standardizedFileURL != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL,
                  !sharedFolderNames.contains(candidate.lowercased()) else { name = stem; break }
            name = candidate
            folder = folder.deletingLastPathComponent()
        }
        let cleaned = name
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: #"(?i)^(setup|install(er)?)[ -]+(?=\S)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)[ -]?(win64[- ]shipping|setup|installer)$"#, with: "", options: .regularExpression)
        return spelledByFolder(cleaned.trimmingCharacters(in: .whitespaces).isEmpty ? stem : cleaned, of: executable)
    }

    /// Folders often spell a game's name better than its program does: `Hollow Knight/hollow_knight.exe`.
    nonisolated private static func spelledByFolder(_ name: String, of executable: URL) -> String {
        func letters(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        func words(_ text: String) -> Int { text.split(separator: " ").count }
        return executable.deletingLastPathComponent().pathComponents.suffix(3).last {
            letters($0) == letters(name) && (words($0) > words(name) || words($0) == words(name) && name == name.lowercased() && $0 != $0.lowercased())
        } ?? name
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
            alert = AppAlert(title: "Rosetta is required", message: "Wine engines are Intel builds, which need Apple's Rosetta. Install it from the library page or Settings › Runtime.")
            return nil
        }
        var session = WineSession(game: game, engine: engine, runtime: runtime)
        session.scopesRegistryToApp = game.isSteamGame || (game.externalPrefixPath != nil && !prefixMates(of: game).isEmpty)
        return session
    }

    /// `heartbeat` knows what the game was launched with; without it, its current settings are taken.
    func recordSession(_ session: PlaySession, heartbeat: SessionHeartbeat? = nil, for id: UUID, announce: Bool = true) {
        let elapsed = session.duration
        if let game = game(id) { try? FileManager.default.removeItem(at: game.heartbeatURL) }
        let performance = heartbeat?.performance.flatMap { $0.isWorthKeeping ? $0 : nil }
        update(id) { game in
            game.totalPlaytime += elapsed
            game.lastSession = session
            // Until now this was when it started. Steam keeps that, or quitting it after a game would make Steam the last
            // one played.
            if !game.isSteamLauncher { game.lastPlayedAt = heartbeat?.lastSeen ?? session.start.addingTimeInterval(elapsed) }
            if let performance { game.keep(performance) }
            // A session that ended in an error doesn't replace a setup that worked. Some games always end that way, so
            // without one it still counts.
            if session.isLong, !session.endedInError || game.knownGood == nil {
                game.knownGood = (heartbeat?.setup ?? KnownGoodSetup(game: game)).proven(by: session)
            }
        }
        refreshLinkHandlers()
        if let game = game(id), game.isSteamLauncher {
            syncSteamLibrary(id)
            return
        }
        Task {
            if heartbeat?.logsFrames == true, let log = game(id)?.lastLogURL { await Task.detached(priority: .utility) { FrameLog.clean(log) }.value }
            await diagnoseLastRun(id)
            guard announce, let game = game(id) else { return }
            let fixes = lastRunReports[id]?.suggestions.count ?? 0
            if session.isQuickCrash {
                let detail = fixes > 0 ? "Found \(fixes) possible fix\(fixes == 1 ? "" : "es") in the log" : "See the General tab for what the log shows"
                show(Toast(symbol: "exclamationmark.triangle.fill", title: "\(game.name) quit after \(Int(elapsed.rounded())) s", detail: detail, tint: .orange), for: id)
            } else {
                let played = elapsed < 60 ? "a quick session" : Format.playtime(elapsed)
                let frames = performance.flatMap { $0.frameRate.seconds > 0 ? " · \(Int($0.frameRate.average.rounded())) fps on average" : nil } ?? ""
                show(Toast(symbol: "flag.checkered", title: "Finished \(game.name)", detail: "Played \(played)\(frames) · \(Format.playtime(game.totalPlaytime)) total"), for: id)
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

    func show(_ toast: Toast, for id: UUID? = nil) {
        toastQueue.append((toast, id))
        guard toastTask == nil else { return }
        toastTask = Task {
            while !toastQueue.isEmpty {
                self.toast = toastQueue.removeFirst()
                // Less time each when more are waiting.
                try? await Task.sleep(for: .seconds(toastQueue.isEmpty ? 3.2 : 2))
                self.toast = nil
                try? await Task.sleep(for: .milliseconds(250))
            }
            toastTask = nil
        }
    }

    func report(_ title: String, _ error: Error) {
        guard !error.isCancellation else { return }
        alert = AppAlert(title: title, message: error.localizedDescription)
    }
}
