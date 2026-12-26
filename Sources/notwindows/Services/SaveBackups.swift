import AppKit

/// A zip of a game's save files, with a .json file next to it saying what's inside.
struct SaveBackup: Codable, Identifiable, Hashable {
    enum Reason: String, Codable {
        case manual, beforeReset, beforeRemove, beforeUninstall, beforeRestore

        var title: String? {
            switch self {
            case .manual: nil
            case .beforeReset: "Before resetting the prefix"
            case .beforeRemove: "Before removing the game"
            case .beforeUninstall: "Before uninstalling"
            case .beforeRestore: "Before restoring another backup"
            }
        }
    }

    var id = UUID()
    var date = Date()
    var reason: Reason
    var gameName: String
    var executable: String?
    var steamAppID: Int?
    var fileCount: Int
    var size: Int64 = 0
    /// Whether it holds everything programs saved in the prefix, rather than only the places known to be this game's.
    var coversPrefix: Bool
    /// The zip. Its place can change along with the library's, so it isn't stored.
    var archive: URL?

    private enum CodingKeys: String, CodingKey { case id, date, reason, gameName, executable, steamAppID, fileCount, size, coversPrefix }

    func isFor(_ game: Game) -> Bool {
        if let steamAppID { return steamAppID == game.steamAppID }
        return gameName == game.name && executable?.lowercased() == game.executableURL?.lastPathComponent.lowercased()
    }
}

/// A file or folder with saves, given from a folder that can be somewhere else after the prefix is made again.
struct SaveLocation: Hashable {
    enum Root: String, CaseIterable {
        /// The prefix user's folder, the Documents in it (usually the Mac's own), C: and the game's folder.
        case user, documents, driveC, install
    }

    let root: Root
    /// Relative to the root, with forward slashes. Never empty, so a root itself can't be meant.
    let path: String
}

extension Game {
    func folder(of root: SaveLocation.Root) -> URL? {
        switch root {
        case .user: userFolder
        case .documents: documentsFolder
        case .driveC: driveC
        case .install: installFolder
        }
    }

    func url(of location: SaveLocation) -> URL? { folder(of: location.root)?.appendingPathComponent(location.path) }
}

/// Finds a game's save files, and packs and unpacks them.
enum SaveFiles {
    /// Backups kept for each game.
    static let kept = 5

    // MARK: Finding

    /// Where the game's saves are. `wikiPaths` are PCGamingWiki's; without any, or on top of them when the prefix is the
    /// game's alone, everything programs save in the prefix is taken.
    static func locations(for game: Game, wikiPaths: [String], isPrefixShared: Bool) -> (locations: [SaveLocation], coversPrefix: Bool) {
        var found = wikiPaths.flatMap { resolve($0, for: game) }
        if let appID = game.steamAppID { found += resolve(#"{{p|steam}}\userdata\{{p|uid}}\\#(appID)"#, for: game) }
        let coversPrefix = !isPrefixShared || found.isEmpty
        if coversPrefix {
            found += [SaveLocation(root: .user, path: "AppData"), SaveLocation(root: .user, path: "Saved Games"),
                      SaveLocation(root: .driveC, path: "users/Public/Documents")]
            // Documents is normally the Mac's own, which is never copied whole.
            if let user = game.userFolder, let documents = game.documentsFolder, isInside(documents, game.driveC) {
                found.append(SaveLocation(root: .user, path: String(documents.path.dropFirst(user.path.count + 1))))
            }
        }
        var seen = Set<SaveLocation>()
        return (found.filter { seen.insert($0).inserted && game.url(of: $0)?.exists == true }, coversPrefix)
    }

    /// The existing files and folders one of PCGamingWiki's paths stands for, such as
    /// `{{p|userprofile\Documents}}\My Games\Skyrim\*.ess`.
    static func resolve(_ wikiPath: String, for game: Game) -> [SaveLocation] {
        guard let token = wikiPath.range(of: #"^\s*\{\{p(ath)?\|[^{}]*\}\}"#, options: [.regularExpression, .caseInsensitive]),
              let bar = wikiPath[token].firstIndex(of: "|") else { return [] }
        let name = wikiPath[wikiPath.index(after: bar)..<token.upperBound].dropLast(2).trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "/", with: #"\"#)
        // What's left of the path. Anything that depends on the player, such as a Steam ID, can be any name.
        let rest = String(wikiPath[token.upperBound...])
            .replacingOccurrences(of: #"\{\{p(ath)?\|[^{}]*\}\}"#, with: "*", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\{\{[^{}]*\}\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"<[^<>]*>"#, with: "*", options: .regularExpression)
        var parts = rest.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0 != "." }
        guard !parts.contains("..") else { return [] }

        var root = SaveLocation.Root.user
        var base: [String] = []
        switch name {
        case "game": root = .install
        case #"userprofile\documents"#: root = .documents
        case "userprofile", "userprofile\\": break
        case "appdata", #"userprofile\appdata\roaming"#: base = ["AppData", "Roaming"]
        case "localappdata", #"userprofile\appdata\local"#: base = ["AppData", "Local"]
        case "locallow", #"userprofile\appdata\locallow"#: base = ["AppData", "LocalLow"]
        case "public": (root, base) = (.driveC, ["users", "Public"])
        case "programdata", "allusersprofile": (root, base) = (.driveC, ["ProgramData"])
        case "steam":
            guard let steam = SteamLibraryScanner.steamRoot(in: game.prefixURL) else { return [] }
            (root, base) = (.driveC, steam.path.dropFirst(game.driveC.path.count).split(separator: "/").map(String.init))
        default: return []
        }
        if root == .user, base.isEmpty, let first = parts.first?.lowercased(), first == "documents" || first == "my documents" {
            root = .documents
            parts.removeFirst()
        }
        // Saves have a name of their own; without one this would be a whole folder shared by many programs.
        guard let first = parts.first, first.contains(where: { $0.isLetter || $0.isNumber }), let folder = game.folder(of: root) else { return [] }
        return matches(base + parts, in: folder).compactMap { path in
            let location = SaveLocation(root: root, path: path)
            return game.url(of: location).map { isAllowed($0, for: game) } == true ? location : nil
        }
    }

    /// The paths below `folder` matching `parts`, each of which can have `*` and ignores case.
    private static func matches(_ parts: [String], in folder: URL) -> [String] {
        var paths = [""]
        for part in parts {
            let pattern = part.replacingOccurrences(of: "[", with: #"\["#)
            paths = paths.flatMap { path -> [String] in
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(path).path)) ?? []
                return names.filter { fnmatch(pattern, $0, FNM_CASEFOLD) == 0 }.sorted().map { path.isEmpty ? $0 : path + "/" + $0 }
            }
        }
        return paths.filter { !$0.isEmpty }
    }

    /// Wine links folders such as Pictures to the Mac's own, which mustn't be copied or written to as a whole.
    private static func isAllowed(_ url: URL, for game: Game) -> Bool {
        if isInside(url, game.driveC) { return true }
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().pathComponents
        let path = url.resolvingSymlinksInPath().pathComponents
        return !home.starts(with: path) && !(path.count == home.count + 1 && path.starts(with: home))
    }

    static func isInside(_ url: URL, _ folder: URL) -> Bool {
        url.resolvingExistingLinks().path.hasPrefix(folder.resolvingExistingLinks().path + "/")
    }

    // MARK: Packing

    /// Folders programs fill by themselves, left out when a whole prefix is copied.
    private static let disposable: Set<String> = [
        "temp", "tmp", "cache", "caches", "code cache", "gpucache", "shadercache", "dxcache", "d3dscache", "glcache", "inetcache", "htmlcache",
        "webcache", "crashdumps", "crashes", "crashpad", "cef",
    ]

    /// Copies the saves into a zip in `folder`. Nil when there are none.
    static func pack(_ locations: [SaveLocation], of game: Game, coversPrefix: Bool, reason: SaveBackup.Reason, into folder: URL) async throws -> SaveBackup? {
        let staging = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        var count = 0
        for location in locations {
            guard let source = game.url(of: location) else { continue }
            let target = staging.appendingPathComponent(location.root.rawValue).appendingPathComponent(location.path)
            // Only the folders of the whole prefix hold other things than saves.
            let isWhole = coversPrefix && (location.path == "AppData" || location.path == "Saved Games" || location.root == .driveC)
            count += try copyFiles(from: source.resolvingSymlinksInPath(), to: target, skipping: isWhole ? disposable : [], replacing: false)
        }
        guard count > 0 else { return nil }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var backup = SaveBackup(reason: reason, gameName: game.name, executable: game.executableURL?.lastPathComponent,
                                steamAppID: game.steamAppID, fileCount: count, coversPrefix: coversPrefix)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var name = formatter.string(from: backup.date)
        if folder.appendingPathComponent(name + ".zip").exists { name += " " + backup.id.uuidString.prefix(4) }
        let archive = folder.appendingPathComponent(name + ".zip")
        do {
            try await ditto(["-c", "-k", staging.path, archive.path])
            backup.archive = archive
            backup.size = ((try? FileManager.default.attributesOfItem(atPath: archive.path))?[.size] as? Int64) ?? 0
            try JSONEncoder().encode(backup).write(to: folder.appendingPathComponent(name + ".json"), options: .atomic)
        } catch {
            // Half a backup is worse than none.
            try? FileManager.default.removeItem(at: archive)
            throw error
        }
        return backup
    }

    /// Unpacks a backup into a temporary folder, which the caller deletes.
    static func unpack(_ archive: URL) async throws -> URL {
        let staging = try temporaryFolder()
        do { try await ditto(["-x", "-k", archive.path, staging.path]) } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return staging
    }

    /// Puts unpacked files back, replacing the ones there now. Files made since the backup stay. Returns how many.
    static func putBack(_ staging: URL, into game: Game) throws -> Int {
        var count = 0
        for root in SaveLocation.Root.allCases {
            let source = staging.appendingPathComponent(root.rawValue)
            guard source.exists, let target = game.folder(of: root) else { continue }
            count += try copyFiles(from: source.resolvingSymlinksInPath(), to: target.resolvingSymlinksInPath(), skipping: [], replacing: true)
        }
        return count
    }

    /// Copies files one by one, without following links, so nothing outside `source` is read. Returns how many.
    private static func copyFiles(from source: URL, to target: URL, skipping: Set<String>, replacing: Bool) throws -> Int {
        let manager = FileManager.default
        let kind = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
        if kind.isSymbolicLink == true { return 0 }
        if kind.isDirectory == true {
            return try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).reduce(0) { count, item in
                if item.isDirectoryURL, skipping.contains(item.lastPathComponent.lowercased()) { return count }
                return try count + copyFiles(from: item, to: target.appendingPathComponent(item.lastPathComponent), skipping: skipping, replacing: replacing)
            }
        }
        guard kind.isRegularFile == true else { return 0 }
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if target.exists {
            // Two of the wiki's paths can overlap.
            guard replacing else { return 0 }
            // Through a copy next to it, so the old file is only lost once the new one is complete.
            let copy = target.deletingLastPathComponent().appendingPathComponent(".notwindows-\(UUID().uuidString)")
            do {
                try manager.copyItem(at: source, to: copy)
                _ = try manager.replaceItemAt(target, withItemAt: copy)
            } catch {
                try? manager.removeItem(at: copy)
                throw error
            }
        } else {
            try manager.copyItem(at: source, to: target)
        }
        return 1
    }

    private static func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("notwindows-saves-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func ditto(_ arguments: [String]) async throws {
        _ = try await ProcessRunner.output(URL(fileURLWithPath: "/usr/bin/ditto"), arguments)
    }

    // MARK: Keeping

    /// Named after the game, so it can be found in Finder, and its ID, since two games can have the same name.
    static func folder(for game: Game) -> URL {
        let name = game.name.replacingOccurrences(of: #"[/:\\\p{Cntrl}]+"#, with: "-", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return Paths.backups.appendingPathComponent("\(name.prefix(60)) \(game.id.uuidString.prefix(8))", isDirectory: true)
    }

    /// The game's backups, newest first. A game that was removed and added again finds its old ones.
    static func backups(of game: Game) -> [SaveBackup] {
        let manager = FileManager.default
        let folders = (try? manager.contentsOfDirectory(at: Paths.backups, includingPropertiesForKeys: nil)) ?? []
        return folders.flatMap { folder -> [SaveBackup] in
            // Renaming a game leaves its folder under the old name.
            let isOwn = folder.lastPathComponent.hasSuffix(" " + game.id.uuidString.prefix(8))
            return list(folder).filter { isOwn || $0.isFor(game) }
        }
        .sorted { $0.date > $1.date }
    }

    private static func list(_ folder: URL) -> [SaveBackup] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }.compactMap { file in
            guard var backup = try? JSONDecoder().decode(SaveBackup.self, from: Data(contentsOf: file)) else { return nil }
            backup.archive = file.deletingPathExtension().appendingPathExtension("zip")
            return backup.archive?.exists == true ? backup : nil
        }
    }

    /// Deletes the oldest of the game's backups past the number kept, sparing one that's being restored.
    static func prune(_ game: Game, sparing: SaveBackup? = nil) {
        for backup in backups(of: game).dropFirst(kept) where backup.id != sparing?.id { delete(backup) }
    }

    static func delete(_ backup: SaveBackup) {
        guard let archive = backup.archive else { return }
        try? FileManager.default.removeItem(at: archive)
        try? FileManager.default.removeItem(at: archive.deletingPathExtension().appendingPathExtension("json"))
    }
}

extension GameLibrary {
    /// Games whose saves are in the same prefix, for which restoring a whole prefix matters too.
    func sharesPrefix(_ game: Game) -> Bool { game.isSteamGame || game.isSteamLauncher || !prefixMates(of: game).isEmpty }

    /// Backs up the game's saves. Nil when it has none. The caller holds the game's state.
    @discardableResult
    func packSaves(of game: Game, reason: SaveBackup.Reason, sparing: SaveBackup? = nil) async throws -> SaveBackup? {
        let isShared = sharesPrefix(game)
        let appID = game.steamAppID ?? compatReports[game.id]?.match?.steamAppID
        // Usually read before, by Smart Setup. Without it, the usual places are taken.
        let wiki = game.isSteamLauncher || !usesWiki ? nil : try? await CompatSources.shared.pcGamingWiki(steamAppID: appID, title: game.name)
        return try await Task.detached(priority: .userInitiated) {
            let (locations, coversPrefix) = SaveFiles.locations(for: game, wikiPaths: wiki?.savePaths ?? [], isPrefixShared: isShared)
            let backup = try await SaveFiles.pack(locations, of: game, coversPrefix: coversPrefix, reason: reason, into: SaveFiles.folder(for: game))
            if backup != nil { SaveFiles.prune(game, sparing: sparing) }
            return backup
        }.value
    }

    func backUpSaves(_ id: UUID, then done: @escaping @MainActor () -> Void = {}) {
        guard let game = game(id), let activity = begin(id, "Backing up saves…") else { return }
        Task {
            defer { end(activity); done() }
            do {
                if let backup = try await packSaves(of: game, reason: .manual) {
                    show(Toast(symbol: "externaldrive.fill.badge.checkmark", title: "Backed up \(game.name)", detail: "\(backup.fileCount) file\(backup.fileCount == 1 ? "" : "s") · \(Format.bytes(backup.size))", tint: .green), for: id)
                } else {
                    alert = AppAlert(title: "No save files found", message: "\(game.name) hasn't saved anything notwindows can find yet. Some games keep saves only online or in their own folder.")
                }
            } catch {
                report("Couldn't back up \(game.name)'s saves", error)
            }
        }
    }

    /// Puts a backup's files back, after backing up the ones there now.
    func restoreSaves(_ backup: SaveBackup, for id: UUID, then done: @escaping @MainActor () -> Void = {}) {
        guard let game = game(id), let archive = backup.archive else { return }
        // Files in a whole prefix can belong to anything that runs in it.
        if let busy = saveUsers(of: game).first(where: { state(of: $0.id).isBusy }) {
            alert = AppAlert(title: "\(busy.name) is running", message: "Stop \(busy.name) first, so it doesn't save over the restored files.")
            return
        }
        guard let activity = begin(id, "Restoring saves…") else { return }
        Task {
            defer { end(activity); done() }
            do {
                let staging = try await SaveFiles.unpack(archive)
                defer { try? FileManager.default.removeItem(at: staging) }
                try await packSaves(of: game, reason: .beforeRestore, sparing: backup)
                let count = try await Task.detached(priority: .userInitiated) { try SaveFiles.putBack(staging, into: game) }.value
                show(Toast(symbol: "clock.arrow.circlepath", title: "Restored \(game.name)'s saves", detail: "\(count) file\(count == 1 ? "" : "s") from \(backup.date.formatted(date: .abbreviated, time: .shortened))", tint: .green), for: id)
            } catch {
                report("Couldn't restore \(game.name)'s saves", error)
            }
        }
    }

    /// Games that can write to the game's saves while they run: Steam syncs them, and a whole prefix has everyone's.
    func saveUsers(of game: Game) -> [Game] {
        [game] + prefixMates(of: game) + (launcher(of: game).map { [$0] } ?? []) + (game.isSteamLauncher ? steamGames(of: game.id) : [])
    }
}
