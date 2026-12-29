import Foundation

struct Game: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    /// Unix path to the Windows executable. Usually inside the prefix, but may live anywhere on disk.
    var executablePath: String = ""
    var arguments: String = ""
    var workingDirectory: String?
    /// Set for games imported in place (e.g. from a Sikarugir wrapper); otherwise the managed prefix is used.
    var externalPrefixPath: String?
    /// nil follows the library's default engine.
    var engineName: String?
    var settings = GameSettings()
    var addedAt = Date()
    var lastPlayedAt: Date?
    var totalPlaytime: TimeInterval = 0
    var isFavorite = false
    var appliedRegistryFingerprint: String?
    var appliedRegistryEngine: String?
    /// Set for games found in a Steam library; they share the Steam launcher's prefix and Wine server.
    var launcherID: UUID?
    var steamAppID: Int?
    var installDirectory: String?
    var lastSession: PlaySession?
    var knownGood: KnownGoodSetup?
    var libraryStatus = LibraryStatus.shown
    /// Identifies the Steam install script last run for the game, which only needs running again when it changes.
    var appliedInstallScript: String?
    var coverChoice = CoverChoice.automatic
    /// Whether to follow the game's frame rate, temperatures, processor and memory use while it runs. Not one of its
    /// settings, since it says nothing about how the game runs.
    var isMeasured = false
    /// What its last measured session used.
    var lastPerformance: PerformanceRecord?
    /// The latest proper session with each renderer, to compare them.
    var rendererResults: [PerformanceRecord] = []

    /// Where the game's cover comes from.
    enum CoverChoice: String, Codable {
        /// Steam's, when there is one.
        case automatic
        case custom
        /// Always the design made from the icon.
        case none
    }

    /// Whether the library lists the game. Its settings and playtime are kept either way.
    enum LibraryStatus: String, Codable {
        case shown
        /// Hidden by the player.
        case hidden
        /// No longer installed in Steam, or on a drive that isn't connected.
        case uninstalled
    }

    init(name: String, executablePath: String = "", settings: GameSettings = GameSettings()) {
        self.name = name
        self.executablePath = executablePath
        self.settings = settings
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        executablePath = try c.decodeIfPresent(String.self, forKey: .executablePath) ?? ""
        arguments = try c.decodeIfPresent(String.self, forKey: .arguments) ?? ""
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        externalPrefixPath = try c.decodeIfPresent(String.self, forKey: .externalPrefixPath)
        engineName = try c.decodeIfPresent(String.self, forKey: .engineName)
        settings = try c.decodeIfPresent(GameSettings.self, forKey: .settings) ?? GameSettings()
        addedAt = try c.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        lastPlayedAt = try c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        totalPlaytime = try c.decodeIfPresent(TimeInterval.self, forKey: .totalPlaytime) ?? 0
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        appliedRegistryFingerprint = try c.decodeIfPresent(String.self, forKey: .appliedRegistryFingerprint)
        appliedRegistryEngine = try c.decodeIfPresent(String.self, forKey: .appliedRegistryEngine)
        launcherID = try c.decodeIfPresent(UUID.self, forKey: .launcherID)
        steamAppID = try c.decodeIfPresent(Int.self, forKey: .steamAppID)
        installDirectory = try c.decodeIfPresent(String.self, forKey: .installDirectory)
        lastSession = try? c.decodeIfPresent(PlaySession.self, forKey: .lastSession)
        knownGood = try? c.decodeIfPresent(KnownGoodSetup.self, forKey: .knownGood)
        appliedInstallScript = try? c.decodeIfPresent(String.self, forKey: .appliedInstallScript)
        coverChoice = (try? c.decodeIfPresent(CoverChoice.self, forKey: .coverChoice)) ?? .automatic
        libraryStatus = (try? c.decodeIfPresent(LibraryStatus.self, forKey: .libraryStatus)) ?? .shown
        isMeasured = (try? c.decodeIfPresent(Bool.self, forKey: .isMeasured)) ?? false
        lastPerformance = try? c.decodeIfPresent(PerformanceRecord.self, forKey: .lastPerformance)
        rendererResults = (try? c.decodeIfPresent([PerformanceRecord].self, forKey: .rendererResults)) ?? []
    }

    /// Whether the game runs the way it did in its last known good session.
    var isKnownGood: Bool { knownGood.map { $0.matches(self) } ?? false }

    /// The name without the characters a file's name can't have.
    var fileName: String {
        name.replacingOccurrences(of: #"[/:\\\p{Cntrl}]+"#, with: "-", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    }

    var directory: URL { Paths.games.appendingPathComponent(id.uuidString, isDirectory: true) }
    var manifestURL: URL { directory.appendingPathComponent("game.json") }
    var iconURL: URL { directory.appendingPathComponent("icon.png") }
    var logsDirectory: URL { directory.appendingPathComponent("Logs", isDirectory: true) }
    var lastLogURL: URL { logsDirectory.appendingPathComponent("last-run.log") }
    /// For programs run in the prefix other than the game.
    var toolsLogURL: URL { logsDirectory.appendingPathComponent("tools.log") }
    var cacheDirectory: URL { directory.appendingPathComponent("Cache", isDirectory: true) }

    var prefixURL: URL {
        if let externalPrefixPath { return URL(fileURLWithPath: externalPrefixPath, isDirectory: true) }
        return directory.appendingPathComponent("prefix", isDirectory: true)
    }

    var driveC: URL { prefixURL.appendingPathComponent("drive_c", isDirectory: true) }

    var isSteamLauncher: Bool { launcherID == nil && executableURL?.lastPathComponent.lowercased() == "steam.exe" }
    var isSteamGame: Bool { launcherID != nil }
    var isPrefixInitialized: Bool { prefixURL.appendingPathComponent("system.reg").exists }

    /// Whether the existing prefix is 32-bit, read from the `#arch=` line Wine writes at the top of system.reg.
    var isPrefix32Bit: Bool? {
        Self.architectures.value(of: prefixURL.appendingPathComponent("system.reg")) { file in
            guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? handle.close() }
            let head = String(decoding: (try? handle.read(upToCount: 512)) ?? Data(), as: UTF8.self)
            if head.contains("#arch=win32") { return true }
            if head.contains("#arch=win64") { return false }
            return nil
        }
    }

    private static let architectures = FileCache<Bool?>()

    var executableURL: URL? { executablePath.isEmpty ? nil : URL(fileURLWithPath: executablePath) }

    /// Steam's install folder for the game, or else the executable's folder.
    var installFolder: URL? {
        installDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? executableURL?.deletingLastPathComponent()
    }

    /// An existing file in the install folder, matching each part of `path` (either slash) regardless of case.
    func installFile(_ path: String) -> URL? {
        guard let folder = installFolder else { return nil }
        guard let url = Self.resolve(path, in: folder), url.exists else { return nil }
        return url
    }

    /// The folder of the prefix's Windows user.
    var userFolder: URL? {
        let users = driveC.appendingPathComponent("users", isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: users.path)) ?? []).filter { $0 != "Public" }
        let user = names.contains(NSUserName()) ? NSUserName() : names.sorted().first
        return user.map { users.appendingPathComponent($0, isDirectory: true) }
    }

    /// The prefix user's Documents folder, which Wine links to the Mac's own Documents.
    var documentsFolder: URL? {
        guard let home = userFolder else { return nil }
        // Wine before 5.0 called it "My Documents".
        return ["Documents", "My Documents"].map { home.appendingPathComponent($0, isDirectory: true) }.first(where: \.exists)
    }

    /// The Mac path of a %DOCUMENTS% or %INSTALLDIR% Windows path. Nil when the folder it starts from is unknown or
    /// the path leads out of it, by `..` or through a link.
    func path(forWindowsPath path: String) -> URL? {
        for (placeholder, folder) in [("%DOCUMENTS%", documentsFolder), ("%INSTALLDIR%", installFolder)]
        where path.range(of: placeholder, options: [.anchored, .caseInsensitive]) != nil {
            guard let folder else { return nil }
            guard let url = Self.resolve(String(path.dropFirst(placeholder.count)), in: folder),
                  url.isInside(folder) else { return nil }
            return url
        }
        return nil
    }

    /// Follows `path` (either slash) from `folder`, matching each existing part regardless of case as Windows does.
    /// Nil for paths containing `..`.
    static func resolve(_ path: String, in folder: URL) -> URL? {
        var url = folder
        for part in path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init) where part != "." {
            guard part != ".." else { return nil }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            url.appendPathComponent(names.first { $0.caseInsensitiveCompare(part) == .orderedSame } ?? part)
        }
        return url
    }

    var resolvedWorkingDirectory: URL? {
        if let workingDirectory, !workingDirectory.isEmpty {
            return URL(fileURLWithPath: workingDirectory, isDirectory: true)
        }
        return executableURL?.deletingLastPathComponent()
    }

    /// Path shown to users, in Windows form when it lives inside the prefix.
    var displayExecutablePath: String {
        guard !executablePath.isEmpty else { return "Not set" }
        let drive = driveC.path
        if executablePath.hasPrefix(drive + "/") {
            return "C:" + executablePath.dropFirst(drive.count).replacingOccurrences(of: "/", with: "\\")
        }
        return (executablePath as NSString).abbreviatingWithTildeInPath
    }
}

struct PlaySession: Codable, Hashable {
    /// Under this, a run that ended in an error counts as a crash at startup.
    static let quickCrashLimit: TimeInterval = 15
    /// A session this long means the setup works.
    static let knownGoodAfter: TimeInterval = 300

    var start: Date
    var duration: TimeInterval
    var exitCode: Int32?
    /// Ended with notwindows' Stop button.
    var wasStopped = false

    var isQuickCrash: Bool { endedInError && duration < Self.quickCrashLimit }
    var isLong: Bool { duration >= Self.knownGoodAfter }
    /// Stopping a game makes it exit with an error, which says nothing about the setup.
    var endedInError: Bool { !wasStopped && (exitCode ?? 0) != 0 }
}

/// The settings a game had in a long session, to tell whether it still runs that way and to go back to them.
struct KnownGoodSetup: Codable, Hashable {
    var date: Date
    var duration: TimeInterval
    var settings: GameSettings
    var engineName: String?
    var executablePath: String
    var arguments: String

    /// The game's settings as they are now, before it's known whether they work.
    init(game: Game) {
        date = Date()
        duration = 0
        settings = game.settings
        engineName = game.engineName
        executablePath = game.executablePath
        arguments = game.arguments
    }

    func proven(by session: PlaySession) -> KnownGoodSetup {
        var copy = self
        copy.date = session.start
        copy.duration = session.duration
        return copy
    }

    func matches(_ game: Game) -> Bool {
        settings.comparable == game.settings.comparable && engineName == game.engineName
            && executablePath == game.executablePath && arguments == game.arguments
    }

    func restore(to game: inout Game) {
        game.settings = settings
        game.engineName = engineName
        game.executablePath = executablePath
        game.arguments = arguments
        game.appliedRegistryFingerprint = nil
    }
}

extension GameSettings {
    /// The settings without the identifiers of their list items and the state of .ini edits, which change without
    /// changing how the game runs.
    var comparable: GameSettings {
        var copy = self
        let id = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        for i in copy.dllOverrides.indices { copy.dllOverrides[i].id = id }
        for i in copy.environment.indices { copy.environment[i].id = id }
        for i in copy.iniEdits.indices {
            copy.iniEdits[i].id = id
            copy.iniEdits[i].isPending = false
        }
        return copy
    }
}

extension URL {
    /// Resolves links in the part of the path that exists, for files that are yet to be created.
    func resolvingExistingLinks() -> URL {
        var existing = standardizedFileURL
        var rest: [String] = []
        while !existing.exists, existing.pathComponents.count > 1 {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return rest.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
    }

    /// Whether this is in `folder`, or would be once it exists, after following links.
    func isInside(_ folder: URL) -> Bool { resolvingExistingLinks().path.hasPrefix(folder.resolvingExistingLinks().path + "/") }
}
