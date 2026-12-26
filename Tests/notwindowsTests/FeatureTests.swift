import AppKit
import Testing
@testable import notwindows

// MARK: - Save backups

struct WikiSavePathTests {
    /// Dying Light's page, as PCGamingWiki writes it.
    private let page = #"""
    ==Game data==
    ===Save game data location===
    {{Game data|
    {{Game data/saves|Windows|{{p|userprofile\Documents}}\DyingLight\out\save\|{{p|userprofile\Documents}}\Dying Light\out\save\}}
    {{Game data/saves|OS X|}}
    {{Game data/saves|Linux|via Heroic: ~/Games/Heroic/drive_c/users/<username>/Documents/DyingLight/out/save/}}
    {{Game data/saves|Steam|{{p|steam}}\userdata\{{p|uid}}\239140\remote\out\<ref>Checked</ref>}}
    {{Game data/saves|Epic Games Store|}}
    }}
    {{Game data/config|Windows|{{p|localappdata}}\Other\}}
    """#

    @Test func readsWindowsSavePaths() {
        #expect(WikiGameInfo(page: "Dying Light", wikitext: page).savePaths == [
            #"{{p|userprofile\Documents}}\DyingLight\out\save\"#, #"{{p|userprofile\Documents}}\Dying Light\out\save\"#,
            #"{{p|steam}}\userdata\{{p|uid}}\239140\remote\out\"#,
        ])
    }
}

extension LibraryTests {
    @Suite(.serialized)
    @MainActor
    struct SaveBackupTests {
        let fake: FakeWine
        var library: GameLibrary { fake.library }

        init() throws { fake = try FakeWine() }

        private func write(_ path: String, _ text: String, in game: Game) throws {
            try makeFile("drive_c/users/me/" + path, in: game.prefixURL, contents: Data(text.utf8))
        }

        private func read(_ path: String, in game: Game) -> String? {
            try? String(contentsOf: game.prefixURL.appendingPathComponent("drive_c/users/me/" + path), encoding: .utf8)
        }

        @Test func findsWhatTheWikiDescribes() throws {
            let game = try fake.addGame("Racer")
            try write("AppData/Local/TekkenGame/Saved/SaveGames/1.sav", "1", in: game)
            try write("AppData/LocalLow/Studio/a.sav", "1", in: game)
            try write("AppData/LocalLow/Studio/a.log", "1", in: game)
            try write("Saved Games/God of War/123/s", "1", in: game)
            func paths(_ wiki: String) -> [String] { SaveFiles.resolve(wiki, for: game).map { "\($0.root.rawValue):\($0.path)" } }

            #expect(paths(#"{{p|localappdata}}\tekkengame\Saved\SaveGames\"#) == ["user:AppData/Local/TekkenGame/Saved/SaveGames"])
            #expect(paths(#"{{p|userprofile\AppData\LocalLow}}\Studio\*.sav"#) == ["user:AppData/LocalLow/Studio/a.sav"])
            #expect(paths(#"{{P|userprofile}}\Saved Games\God of War\{{p|uid}}\"#) == ["user:Saved Games/God of War/123"])
            #expect(paths(#"{{p|game}}\Racer.exe"#) == ["install:Racer.exe"])
            // Never a whole shared folder, nor anything above one.
            for wiki in [#"{{p|game}}\"#, #"{{p|localappdata}}\"#, #"{{p|localappdata}}\*\"#, #"{{p|localappdata}}\..\Local"#, #"{{p|hkcu}}\Software"#, "~/Library/x"] {
                #expect(paths(wiki).isEmpty, "\(wiki)")
            }
        }

        @Test func neverTakesTheMacsWholeDocuments() throws {
            let game = try fake.addGame("Docs")
            let user = game.prefixURL.appendingPathComponent("drive_c/users/me")
            try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
            for folder in ["Documents", "Pictures"] {
                try FileManager.default.createSymbolicLink(at: user.appendingPathComponent(folder), withDestinationURL: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(folder))
            }
            for wiki in [#"{{p|userprofile\Documents}}\"#, #"{{p|userprofile}}\Documents\"#, #"{{p|userprofile}}\Pictures\"#, #"{{p|userprofile\Documents}}\*"#] {
                #expect(SaveFiles.resolve(wiki, for: game).isEmpty, "\(wiki)")
            }
            #expect(!SaveFiles.locations(for: game, wikiPaths: [], isPrefixShared: false).locations.contains { $0.path.hasPrefix("Documents") })
        }

        @Test func backsUpAndRestores() async throws {
            let game = try fake.addGame("Saver")
            try write("AppData/Roaming/Saver/slot1", "old", in: game)
            try write("AppData/Local/Temp/junk", "x", in: game)
            let backup = try #require(try await library.packSaves(of: game, reason: .manual))
            #expect(backup.fileCount == 1 && backup.coversPrefix && backup.size > 0)

            try write("AppData/Roaming/Saver/slot1", "new", in: game)
            try write("AppData/Roaming/Saver/slot2", "later", in: game)
            library.restoreSaves(backup, for: game.id)
            #expect(await fake.wait { library.state(of: game.id) == .idle })
            #expect(read("AppData/Roaming/Saver/slot1", in: game) == "old")
            #expect(read("AppData/Roaming/Saver/slot2", in: game) == "later")

            // What was there before restoring is safe too.
            let before = try #require(SaveFiles.backups(of: game).first)
            #expect(before.reason == .beforeRestore && before.fileCount == 2)
            library.restoreSaves(before, for: game.id)
            #expect(await fake.wait { library.state(of: game.id) == .idle })
            #expect(read("AppData/Roaming/Saver/slot1", in: game) == "new")
        }

        @Test func aSharedPrefixOnlyGivesUpTheGamesOwnSaves() async throws {
            let (steam, game) = try fake.addSteam()
            try write("AppData/Local/Racer/save", "mine", in: steam)
            try write("AppData/Local/Other/save", "theirs", in: steam)
            try makeFile("drive_c/Program Files (x86)/Steam/userdata/99/7/remote/cloud", in: steam.prefixURL)
            try makeFile("drive_c/Program Files (x86)/Steam/userdata/99/8/remote/cloud", in: steam.prefixURL)
            let (locations, coversPrefix) = SaveFiles.locations(for: game, wikiPaths: [#"{{p|localappdata}}\Racer\"#], isPrefixShared: library.sharesPrefix(game))
            #expect(!coversPrefix)
            #expect(Set(locations.map(\.path)) == ["AppData/Local/Racer", "Program Files (x86)/Steam/userdata/99/7"])
        }

        @Test func keepsTheLastFewAndSurvivesRemoval() async throws {
            let game = try fake.addGame("Often")
            #expect(try await library.packSaves(of: game, reason: .manual) == nil)
            try write("Saved Games/Often/s", "1", in: game)
            for _ in 0..<7 { try await library.packSaves(of: game, reason: .manual) }
            #expect(SaveFiles.backups(of: game).count == SaveFiles.kept)
            #expect(await library.remove(game, backingUp: true))
            #expect(!game.directory.exists)
            #expect(SaveFiles.backups(of: game).first?.reason == .beforeRemove)
            // The same game added again finds them.
            #expect(SaveFiles.backups(of: try fake.addGame("Often")).count == SaveFiles.kept)
            #expect(SaveFiles.backups(of: try fake.addGame("Different")).isEmpty)
        }

        @Test func resettingBacksUpFirst() async throws {
            let game = try fake.addGame("Reset")
            try write("AppData/Roaming/Reset/s", "1", in: game)
            library.resetPrefix(game.id, backingUp: true)
            #expect(await fake.wait { library.state(of: game.id) == .idle && read("AppData/Roaming/Reset/s", in: game) == nil })
            #expect(library.game(game.id)?.isPrefixInitialized == true)
            let backup = try #require(SaveFiles.backups(of: game).first)
            #expect(backup.reason == .beforeReset)
        }
    }

    // MARK: - Covers, defaults and shortcuts

    @Suite(.serialized)
    @MainActor
    struct LibraryFeatureTests {
        let fake: FakeWine
        var library: GameLibrary { fake.library }

        init() throws { fake = try FakeWine() }

        private func picture(_ color: NSColor, width: Int = 300, height: Int = 450) throws -> Data {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                       isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            color.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            NSGraphicsContext.restoreGraphicsState()
            return try #require(bitmap.representation(using: .png, properties: [:]))
        }

        @Test(arguments: ["7/library_600x900.jpg", "7/0a1b/library_600x900.jpg", "7_library_600x900.jpg"])
        func usesTheCoverSteamHas(_ path: String) async throws {
            let (steam, game) = try fake.addSteam()
            try makeFile("drive_c/Program Files (x86)/Steam/appcache/librarycache/" + path, in: steam.prefixURL, contents: picture(.red))
            library.findCovers()
            await library.coverTask?.value
            #expect(library.covers[game.id] != nil)
            #expect(library.palettes[game.id] != nil)
            #expect(library.covers[steam.id] == nil)

            // The player's choice stays, and so does having none.
            library.setCover(try picture(.blue), for: game.id)
            #expect(library.game(game.id)?.coverChoice == .custom)
            library.resetCover(.none, for: game.id)
            library.findCovers()
            await library.coverTask?.value
            #expect(library.covers[game.id] == nil)
            library.resetCover(.automatic, for: game.id)
            #expect(await fake.wait { library.covers[game.id] != nil })
        }

        @Test func readsWhereTheStoreKeepsACover() {
            func url(_ assets: String) -> String? {
                CoverArt.listedURL(inStoreItem: Data(#"{"response":{"store_items":[{"appid":7,"assets":\#(assets)}]}}"#.utf8))?.absoluteString
            }
            let base = "https://shared.steamstatic.com/store_item_assets/steam/apps/7/"
            #expect(url(#"{"asset_url_format":"steam/apps/7/${FILENAME}?t=1","library_capsule":"ab/c.jpg","library_capsule_2x":"ab/c_2x.jpg"}"#) == base + "ab/c_2x.jpg?t=1")
            #expect(url(#"{"asset_url_format":"steam/apps/7/${FILENAME}?t=1","library_capsule":"ab/c.jpg"}"#) == base + "ab/c.jpg?t=1")
            for broken in [#"{"asset_url_format":"steam/apps/7/${FILENAME}"}"#, #"{"asset_url_format":"https://example.com/${FILENAME}","library_capsule":"c.jpg"}"#, "{}"] {
                #expect(url(broken) == nil, "\(broken)")
            }
        }

        @Test func refusesTinyAndBrokenCovers() throws {
            let game = try fake.addGame("Cover")
            library.setCover(Data("not a picture".utf8), for: game.id)
            #expect(library.alert != nil && library.game(game.id)?.coverChoice == .automatic)
        }

        @Test func newGamesStartWithTheDefaults() throws {
            var game = try fake.addGame("Template")
            game.settings.direct3DBackend = .dxvk
            game.settings.frameLimit = 60
            game.settings.wineRosetta = true
            game.settings.environment = [EnvironmentVariable(key: "A", value: "1")]
            library.save(game)
            library.setDefaultSettings(from: game.id)

            let defaults = try #require(GameLibrary.readDefaultSettings())
            #expect(defaults.frameLimit == 60 && defaults.direct3DBackend == .dxvk && !defaults.wineRosetta && defaults.environment.isEmpty)

            // Added to a prefix, its sync mode still follows the games there.
            library.update(game.id) { $0.settings.msync = false }
            library.autoApplyCompat = false
            let added = library.installGame(setup: URL(fileURLWithPath: "/nowhere/setup.exe"), name: "New", prefix: game.prefixURL)
            #expect(added.settings.frameLimit == 60 && !added.settings.msync)
            library.setDefaultSettings(from: nil)
            #expect(GameLibrary.readDefaultSettings() == nil && library.startingSettings(for: game).frameLimit == 0)
        }

        @Test func resettingCanBeUndone() throws {
            let game = try fake.addGame("Tweaked")
            library.update(game.id) { $0.settings.retinaMode = true; $0.arguments = "-dx11"; $0.engineName = "Fake"; $0.totalPlaytime = 99 }
            library.resetSettings(game.id)
            let reset = try #require(library.game(game.id))
            #expect(!reset.settings.retinaMode && reset.arguments.isEmpty)
            #expect(reset.engineName == "Fake" && reset.totalPlaytime == 99)
            library.undoSettings(game.id)
            #expect(library.game(game.id)?.settings.retinaMode == true && library.game(game.id)?.arguments == "-dx11")
        }

        @Test func launchLinksStartTheirGame() async throws {
            let game = try fake.addGame("Linked")
            #expect(LaunchShortcuts.gameID(in: LaunchShortcuts.link(for: game.id)) == game.id)
            for link in ["notwindows://launch/", "notwindows://launch/x", "notwindows://open-url/\(game.id)", "https://launch/\(game.id)", "notwindows://launch/\(game.id)/x"] {
                #expect(LaunchShortcuts.gameID(in: URL(string: link)!) == nil, "\(link)")
            }
            #expect(library.openLaunchLink(LaunchShortcuts.link(for: game.id))?.id == game.id)
            #expect(await fake.wait { library.state(of: game.id).isRunning })
            #expect(library.recentGames.map(\.id) == [game.id])
            library.stop(game.id, force: true)
            #expect(await fake.wait { library.state(of: game.id) == .idle })
            library.openLaunchLink(LaunchShortcuts.link(for: UUID()))
            #expect(library.alert?.title == "Game not found")
        }

        @Test func makesIconFiles() throws {
            let image = try #require(NSImage(data: picture(.green)))
            let icon = try #require(LaunchShortcuts.icns(image))
            #expect(icon.prefix(4) == Data("icns".utf8))
            #expect(NSImage(data: icon)?.representations.count == 5)
        }
    }

    // MARK: - Uninstalling

    @Suite(.serialized)
    @MainActor
    struct UninstallTests {
        let fake: FakeWine
        var library: GameLibrary { fake.library }

        init() throws { fake = try FakeWine() }

        private func add(_ path: String, name: String = "Game", in prefix: Game? = nil) throws -> Game {
            var game = Game(name: name)
            if let prefix { game.externalPrefixPath = prefix.prefixURL.path } else { try makeFile("system.reg", in: game.prefixURL, contents: Data("#arch=win64\n".utf8)) }
            game.executablePath = try makeFile("drive_c/" + path, in: game.prefixURL).path
            library.save(game)
            return game
        }

        private func method(_ game: Game) -> UninstallMethod { GameUninstaller.method(for: game, others: library.games) }

        private func folder(_ method: UninstallMethod, in game: Game) -> String? {
            guard case .trash(let url) = method else { return nil }
            return String(url.resolvingSymlinksInPath().path.dropFirst(game.driveC.resolvingSymlinksInPath().path.count + 1))
        }

        private func register(_ values: String, in game: Game) throws {
            let text = "WINE REGISTRY Version 2\n#arch=win64\n\n[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\Uninstall\\\\Game_is1] 1795894275\n#time=1\n\(values)\n\n[Software\\\\Other] 1\n\"UninstallString\"=\"no\"\n"
            try makeFile("system.reg", in: game.prefixURL, contents: Data(text.utf8))
        }

        @Test(arguments: [
            ("Games/Foo/foo.exe", "Games/Foo"), ("Foo/bin/x64/foo.exe", "Foo"), ("Program Files (x86)/EA/Foo/foo.exe", "Program Files (x86)/EA/Foo"),
            ("Games/Unreal/Proj/Binaries/Win64/p.exe", "Games/Unreal"), ("users/me/AppData/Local/Programs/Foo/foo.exe", "users/me/AppData/Local/Programs/Foo"),
        ])
        func trashesOnlyTheGamesFolder(_ path: String, _ expected: String) throws {
            let game = try add(path)
            if path.contains("Unreal") { try makeFile("drive_c/Games/Unreal/Engine/Binaries/x", in: game.prefixURL) }
            #expect(folder(method(game), in: game) == expected)
        }

        @Test(arguments: ["foo.exe", "windows/foo.exe", "windows/system32/bin/foo.exe", "Program Files/foo.exe", "Program Files/Common Files/X/foo.exe",
                          "Games/foo.exe", "users/me/foo.exe", "users/me/Desktop/foo.exe", "users/me/AppData/Local/foo.exe", "ProgramData/foo.exe"])
        func neverTrashesSharedFolders(_ path: String) throws {
            let game = try add(path)
            guard case .showInFinder = method(game) else { Issue.record("\(path): \(method(game))"); return }
            var folder = game.driveC
            while folder.path != "/" {
                #expect(GameUninstaller.isShared(folder, in: game))
                folder.deleteLastPathComponent()
            }
        }

        @Test func leavesFilesElsewhereAlone() throws {
            var game = Game(name: "Outside")
            try makeFile("system.reg", in: game.prefixURL)
            let outside = try temporaryFolder()
            game.executablePath = try makeFile("Downloads/game.exe", in: outside).path
            library.save(game)
            guard case .showInFinder = method(game) else { Issue.record("trashes files outside"); return }
            // Through a link in the prefix it's still outside.
            try FileManager.default.createDirectory(at: game.driveC, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: game.driveC.appendingPathComponent("Linked"), withDestinationURL: outside.appendingPathComponent("Downloads"))
            game.executablePath = game.driveC.appendingPathComponent("Linked/game.exe").path
            library.save(game)
            guard case .showInFinder = method(game) else { Issue.record("follows a link out"); return }
        }

        @Test func refusesAFolderWithAnotherGame() throws {
            let first = try add("Games/Pack/one.exe", name: "One")
            let second = try add("Games/Pack/two/two.exe", name: "Two", in: first)
            guard case .unavailable(let reason) = method(first) else { Issue.record("would delete Two"); return }
            #expect(reason.contains("Two"))
            #expect(folder(method(second), in: second) == "Games/Pack/two")
        }

        @Test func leavesLaunchersGamesToThem() throws {
            let game = try add("Program Files/Epic Games/Foo/Binaries/Win64/foo.exe")
            try makeFile("drive_c/Program Files/Epic Games/Foo/.egstore/x", in: game.prefixURL)
            #expect(method(game) == .launcher("the Epic Games Launcher"))
            let (steam, steamGame) = try fake.addSteam()
            #expect(method(steamGame) == .steam(appID: 7))
            guard case .unavailable = method(steam) else { Issue.record("would delete Steam"); return }
        }

        @Test func findsTheGamesOwnUninstaller() throws {
            let game = try add("Games/Listed/bin/listed.exe")
            try makeFile("drive_c/Games/Listed/unins000.exe", in: game.prefixURL)
            for values in [
                #""DisplayName"="Listed\x2122"\#n"InstallLocation"="C:\\Games\\Listed\\"\#n"UninstallString"="\"C:\\Games\\Listed\\unins000.exe\" /LOG""#,
                #""DisplayIcon"="C:\\Games\\Listed\\bin\\listed.exe,0"\#n"UninstallString"="C:\\Games\\Listed\\unins000.exe /LOG""#,
                #""UninstallString"=str(2):"C:\\Games\\Listed\\unins000.exe /LOG""#,
            ] {
                try register(values, in: game)
                guard case .program(let program) = method(game) else { Issue.record("\(values)"); continue }
                #expect(program.arguments == [#"C:\Games\Listed\unins000.exe"#, "/LOG"])
                if values.contains("DisplayName") { #expect(program.name == "Listed™") }
            }
            // Windows Installer is told to remove, not change.
            try register(#""InstallLocation"="C:\\Games\\Listed"\#n"UninstallString"="MsiExec.exe /I{12-34}""#, in: game)
            guard case .program(let program) = method(game) else { Issue.record("no installer"); return }
            #expect(program.arguments == ["msiexec", "/X{12-34}"])
            // One whose program is gone, or that covers a shared folder, is no use.
            try register(#""InstallLocation"="C:\\Games\\Listed"\#n"UninstallString"="C:\\Gone\\unins000.exe""#, in: game)
            #expect(folder(method(game), in: game) == "Games/Listed")
            try register(#""InstallLocation"="C:\\Games"\#n"UninstallString"="C:\\Games\\Listed\\unins000.exe""#, in: game)
            if case .program = method(game) {} else { Issue.record("ignored the uninstaller's own folder") }
        }

        @Test func runsTheUninstaller() async throws {
            let game = try add("Games/Listed/listed.exe", name: "Listed")
            try makeFile("drive_c/Games/Listed/unins000.exe", in: game.prefixURL)
            try register(#""InstallLocation"="C:\\Games\\Listed"\#n"UninstallString"="C:\\Games\\Listed\\unins000.exe /S""#, in: game)
            // Cancelled in the uninstaller: nothing changes, even if it was to leave the library.
            try makeFile("cancels", in: game.prefixURL)
            await library.uninstall(game.id, by: method(game), removing: true)
            #expect(library.game(game.id) != nil && game.executableURL?.exists == true)
            #expect(fake.calls(game).contains(#"C:\Games\Listed\unins000.exe /S"#))

            try FileManager.default.removeItem(at: game.prefixURL.appendingPathComponent("cancels"))
            await library.uninstall(game.id, by: method(game))
            #expect(library.game(game.id) != nil && game.executableURL?.exists == false)
            #expect(library.state(of: game.id) == .idle)
        }

        @Test func trashesAndRemoves() async throws {
            let host = try add("Games/Host/host.exe", name: "Host")
            let game = try add("Games/Guest/guest.exe", name: "Guest", in: host)
            await library.uninstall(game.id, by: method(game), removing: true)
            #expect(library.game(game.id) == nil && game.executableURL?.exists == false)
            #expect(host.executableURL?.exists == true && library.game(host.id) != nil)
        }

        @Test func doesNothingToARunningGame() async throws {
            let game = try add("Games/Busy/busy.exe", name: "Busy")
            let method = method(game)
            library.play(game.id)
            #expect(await fake.wait { library.state(of: game.id).isRunning })
            await library.uninstall(game.id, by: method, removing: true)
            #expect(game.executableURL?.exists == true && library.alert != nil)
            library.stop(game.id, force: true)
            #expect(await fake.wait { library.state(of: game.id) == .idle })
        }

        @Test func handsSteamGamesToSteam() async throws {
            let (steam, game) = try fake.addSteam()
            library.play(steam.id)
            #expect(await fake.wait { library.state(of: steam.id).isRunning })
            try fake.logOn(steam)
            await library.uninstall(game.id, by: method(game))
            #expect(await fake.wait { fake.calls(steam).contains { $0.hasSuffix("steam://uninstall/7") } })
            #expect(library.game(game.id) != nil && game.executableURL?.exists == true)
            library.stop(steam.id, force: true)
            #expect(await fake.wait { library.state(of: steam.id) == .idle })
        }
    }
}

// MARK: - Frame limit

struct AppearanceTests {
    @MainActor @Test func overridesTheSystemOnlyWhenChosen() {
        _ = NSApplication.shared
        defer { NSApp.appearance = nil }
        for (choice, name) in [(Appearance.light, NSAppearance.Name.aqua), (.dark, .darkAqua)] {
            choice.apply()
            #expect(NSApp.appearance?.name == name)
        }
        Appearance.system.apply()
        #expect(NSApp.appearance == nil)
    }
}

struct FrameLimitTests {
    private func environment(_ change: (inout GameSettings) -> Void) -> [String: String] {
        var settings = GameSettings()
        change(&settings)
        let engine = Engine(name: "WS12WineSikarugir11.0_1", directory: URL(fileURLWithPath: "/engine"))
        return WineEnvironment.make(engine: engine, runtime: Runtime(name: "Template-1", directory: URL(fileURLWithPath: "/runtime")), prefix: URL(fileURLWithPath: "/prefix"), settings: settings, base: [:])
    }

    private func display(_ hertz: Double, granularity: Double? = nil) -> DisplayTiming { DisplayTiming(granularity: granularity ?? 1 / hertz, shortestFrame: 1 / hertz) }

    /// Those at 60 Hz are what DXMT measured with a real Wine.
    @Test(arguments: [(60, 60, 60), (60, 30, 30), (60, 40, 30), (60, 50, 30), (60, 75, 60), (60, 90, 60), (59.94, 60, 60), (59.94, 30, 30),
                      (120, 50, 40), (120, 90, 60), (120, 120, 120), (144, 60, 48), (75, 40, 38), (75, 38, 38), (60, 20, 20)])
    func knowsWhatFitsTheDisplay(hertz: Double, limit: Int, rate: Int) {
        #expect(display(hertz).shownRate(for: limit) == rate)
    }

    @Test func offersRatesThatFitTheDisplay() {
        #expect(display(60).fittingRates == [30, 60] && display(59.94).fittingRates == [30, 60] && display(50).fittingRates == [50])
        #expect(display(120).fittingRates == [30, 40, 60, 120] && display(144).fittingRates == [36, 48, 72, 144])
        // Displays that vary their rate: in steps, or freely.
        #expect(display(120, granularity: 1 / 240).fittingRates == [30, 35, 40, 48, 60, 80, 120])
        #expect(display(120, granularity: 0).fittingRates == nil && display(120, granularity: 0).shownRate(for: 50) == 50)
        for hertz in [50.0, 59.94, 60, 75, 100, 120, 144, 165, 240] {
            for rate in display(hertz).fittingRates ?? [] { #expect(display(hertz).shownRate(for: rate) == rate, "\(rate) at \(hertz) Hz") }
        }
    }

    @Test func tellsEachRenderer() {
        let dxmt = environment { $0.direct3DBackend = .dxmt; $0.direct3D9Backend = .wined3d; $0.frameLimit = 60 }
        #expect(dxmt["DXMT_CONFIG"] == "d3d11.preferredMaxFrameRate=60" && dxmt["DXVK_FRAME_RATE"] == nil)
        let dxvk = environment { $0.direct3DBackend = .dxvk; $0.frameLimit = 60 }
        #expect(dxvk["DXVK_FRAME_RATE"] == "60" && dxvk["DXVK_CONFIG"]?.contains("dxgi.maxFrameRate = 60; d3d9.maxFrameRate = 60") == true && dxvk["DXMT_CONFIG"] == nil)
        let metal = environment { $0.direct3DBackend = .d3dmetal; $0.direct3D9Backend = .wined3d; $0.frameLimit = 60 }
        #expect(metal["D3DM_MAX_FPS"] == "60" && metal["DXMT_CONFIG"] == nil && metal["DXVK_CONFIG"] == nil)
        #expect(environment { _ in }["DXMT_CONFIG"] == nil && environment { $0.direct3DBackend = .d3dmetal }["D3DM_MAX_FPS"] == nil)
    }

    @Test func keepsThePlayersOwnConfiguration() {
        let env = environment { $0.frameLimit = 60; $0.environment = [EnvironmentVariable(key: "DXMT_CONFIG", value: "d3d11.metalSpatialUpscaleFactor=2")] }
        #expect(env["DXMT_CONFIG"] == "d3d11.preferredMaxFrameRate=60;d3d11.metalSpatialUpscaleFactor=2")
    }
}
