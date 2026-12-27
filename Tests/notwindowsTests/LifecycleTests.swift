import AppKit
import Testing
@testable import notwindows

/// Suites that point NOTWINDOWS_HOME at their own folder. It's one setting for the whole process, so they take turns.
@Suite(.serialized)
enum LibraryTests {}

/// A library whose Wine engine is a pair of shell scripts, so launches run for real without Wine. A program "runs"
/// while `running` exists in its prefix, and every call is noted in `calls.log` there.
@MainActor
struct FakeWine {
    let library: GameLibrary

    static let wine = #"""
    #!/bin/sh
    cd "$WINEPREFIX" 2>/dev/null
    printf '%s\n' "$*" >> calls.log
    case "$1" in
    wineboot) sleep 0.5; mkdir -p drive_c; echo "#arch=win64" > system.reg ;;
    regedit) grep -q '"ActiveUser"=dword:00000000' "$3" && echo cleared >> calls.log; exit 0 ;;
    reg)
        # Like a real first command in a prefix, leave a server behind that holds on to stderr.
        [ -f slowserver ] && (trap '' HUP; exec sleep 20 <&- >&-) &
        [ -f activeuser ] && [ "$5" = ActiveUser ] && echo "    ActiveUser    REG_DWORD    0x2a"
        exit 0 ;;
    taskkill) [ -f stubborn ] || rm -f running ;;
    /nowhere/*) exit 1 ;;
    *unins000.exe) [ -f cancels ] || rm -rf drive_c/Games/Listed; exit 0 ;;
    *) case "$2" in steam://*) exit 0 ;; esac
       [ "$2" = -shutdown ] && { rm -f running; exit 0; }
       touch running; while [ -f running ]; do sleep 0.1; done ;;
    esac
    """#
    static let server = #"""
    #!/bin/sh
    cd "$WINEPREFIX" 2>/dev/null
    case "$1" in
    -k) echo killed >> calls.log; rm -f running ;;
    -w) while [ -f running ]; do sleep 0.1; done ;;
    esac
    """#

    init() throws {
        let home = try temporaryFolder()
        setenv("NOTWINDOWS_HOME", home.path, 1)
        for (name, script) in [("wine", Self.wine), ("wineserver", Self.server)] {
            let file = try makeFile("Engines/Fake/wswine.bundle/bin/\(name)", in: home, contents: Data(script.utf8))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try makeFile("Runtime/Template-1/Contents/Frameworks/renderer/dxmt/version", in: home, contents: Data("1".utf8))
        library = GameLibrary(engines: EngineManager(), runtime: RuntimeManager())
        library.closeGracePeriod = 1
        library.downloadsCovers = false
        library.usesWiki = false
        let trash = home.appendingPathComponent("Trash")
        library.moveToTrash = {
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent(UUID().uuidString))
        }
    }

    func addGame(_ name: String, initialized: Bool = true) throws -> Game {
        var game = Game(name: name)
        if initialized { try makeFile("system.reg", in: game.prefixURL, contents: Data("#arch=win64\n".utf8)) }
        game.executablePath = try makeFile("drive_c/Games/\(name)/\(name).exe", in: game.prefixURL).path
        library.save(game)
        return game
    }

    /// A real process that macOS reports the way it does a Windows program on CrossOver 24.
    func startProgram(_ path: String, in prefix: URL, loader: String = Paths.engines.path + "/Fake/wswine.bundle/lib/wine/../../bin/wine") async throws -> Process {
        let folder = try temporaryFolder()
        let source = try makeFile("wait.c", in: folder, contents: Data("#include <unistd.h>\nint main(void) { sleep(20); }".utf8))
        let process = Process()
        process.executableURL = try makeFile("winetemp-1-2-3-0/Program.exe", in: folder)
        _ = try await ProcessRunner.output(URL(fileURLWithPath: "/usr/bin/clang"), ["-o", process.executableURL!.path, source.path])
        process.arguments = [path]
        process.environment = ["WINEPREFIX": prefix.path, "WINELOADER": loader]
        try process.run()
        return process
    }

    func addSteam() throws -> (steam: Game, game: Game) {
        var steam = Game(name: "Steam")
        try makeFile("system.reg", in: steam.prefixURL, contents: Data("#arch=win64\n".utf8))
        steam.executablePath = try makeFile("drive_c/Program Files (x86)/Steam/Steam.exe", in: steam.prefixURL).path
        library.save(steam)
        var game = Game(name: "Racer")
        game.launcherID = steam.id
        game.steamAppID = 7
        game.externalPrefixPath = steam.prefixURL.path
        game.executablePath = try makeFile("drive_c/Program Files (x86)/Steam/steamapps/common/racer/racer.exe", in: steam.prefixURL).path
        game.installDirectory = game.executableURL?.deletingLastPathComponent().path
        library.save(game)
        return (steam, game)
    }

    func calls(_ game: Game) -> [String] {
        ((try? String(contentsOf: game.prefixURL.appendingPathComponent("calls.log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func logOn(_ steam: Game) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        try makeFile("drive_c/Program Files (x86)/Steam/logs/connection_log.txt", in: steam.prefixURL,
                     contents: Data("[\(formatter.string(from: Date()))] [Logged On, 4, 3] [U:1:1] processing complete\r\n".utf8))
    }

    /// Waits for `condition`, returning whether it came true in time.
    func wait(_ seconds: TimeInterval = 8, for condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }
}

extension LibraryTests {
    @Suite(.serialized)
    @MainActor
    struct LifecycleTests {
        let fake: FakeWine
        var library: GameLibrary { fake.library }

        init() throws { fake = try FakeWine() }

        private func isRunning(_ game: Game) -> Bool { library.state(of: game.id).isRunning }
        private func isIdle(_ game: Game) -> Bool { library.state(of: game.id) == .idle }

        @Test func playsStopsAndRecordsASession() async throws {
            let game = try fake.addGame("Solo")
            library.play(game.id)
            #expect(await fake.wait { isRunning(game) })
            #expect(game.heartbeatURL.exists)
            library.stop(game.id)
            #expect(await fake.wait { isIdle(game) })
            #expect(fake.calls(game).contains("taskkill /IM Solo.exe"))
            #expect(library.game(game.id)?.lastSession?.wasStopped == true)
            #expect(!game.heartbeatURL.exists)
        }

        @Test func killsAGameThatWontClose() async throws {
            let game = try fake.addGame("Stubborn")
            try makeFile("stubborn", in: game.prefixURL)
            library.play(game.id)
            #expect(await fake.wait { isRunning(game) })
            library.stop(game.id)
            #expect(await fake.wait { isIdle(game) })
            #expect(fake.calls(game).contains("killed"))
        }

        @Test func overlappingPreparesMakeThePrefixOnce() async throws {
            let game = try fake.addGame("Fresh", initialized: false)
            async let background: Void = library.prepareInBackground(game.id)
            async let first = library.prepare(game.id)
            async let second = library.prepare(game.id)
            let results = await (background, first, second)
            #expect(results.1 && results.2)
            #expect(fake.calls(game).filter { $0.hasPrefix("wineboot") }.count <= 1)
            #expect(isIdle(game))
            #expect(library.preparations.isEmpty)
        }

        @Test func stopWhilePreparingCancelsTheLaunch() async throws {
            let game = try fake.addGame("Cancelled", initialized: false)
            library.play(game.id)
            #expect(await fake.wait { !library.preparations.isEmpty })
            library.stop(game.id)
            #expect(isIdle(game))
            // The prefix isn't left half made, and the game can't be removed from under it.
            #expect(!library.remove(game))
            #expect(await fake.wait { library.preparations.isEmpty })
            try await Task.sleep(for: .milliseconds(300))
            #expect(isIdle(game))
            #expect(library.game(game.id)?.isPrefixInitialized == true)
            #expect(!fake.calls(game).contains { $0.contains("Cancelled.exe") })
        }

        @Test func aToolDoesntEndARunningGamesSession() async throws {
            let game = try fake.addGame("Busy")
            library.play(game.id)
            #expect(await fake.wait { isRunning(game) })
            library.open(.winecfg, for: game.id)
            #expect(await fake.wait { fake.calls(game).contains("winecfg") })
            #expect(isRunning(game))
            #expect(!library.remove(game))
            #expect(game.manifestURL.exists)
            library.stop(game.id, force: true)
            #expect(await fake.wait { isIdle(game) })
        }

        @Test func recordsASessionThatEndedWhileAway() async throws {
            let game = try fake.addGame("Away")
            let start = Date().addingTimeInterval(-600)
            try JSONEncoder().encode(SessionHeartbeat(start: start, lastSeen: start.addingTimeInterval(400))).write(to: game.heartbeatURL)
            await library.resumeSessions()
            #expect(library.game(game.id)?.lastPlayedAt == start.addingTimeInterval(400))
            #expect(abs((library.game(game.id)?.totalPlaytime ?? 0) - 400) < 1)
            #expect(!game.heartbeatURL.exists)
        }

        @Test func anOrdinaryLaunchAsksWineForNothing() async throws {
            let game = try fake.addGame("Quick")
            library.play(game.id)
            #expect(await fake.wait { isRunning(game) })
            library.stop(game.id, force: true)
            #expect(await fake.wait { isIdle(game) })
            #expect(fake.calls(game).filter { $0.hasPrefix("regedit") }.count == 1)
            library.play(game.id)
            #expect(await fake.wait { isRunning(game) })
            // The registry settings, crash dialog included, were written the first time.
            #expect(fake.calls(game).filter { $0.hasPrefix("regedit") }.count == 1)
            #expect(!fake.calls(game).contains { $0.hasPrefix("reg ") })
            library.stop(game.id, force: true)
            #expect(await fake.wait { isIdle(game) })
        }

        // MARK: Known good

        @Test func knownGoodIsWhatTheGameWasLaunchedWith() async throws {
            let game = try fake.addGame("Good")
            library.update(game.id) { $0.settings.direct3DBackend = .dxmt }
            library.play(game.id)
            #expect(await fake.wait { isRunning(game) })
            library.update(game.id) { $0.settings.direct3DBackend = .dxvk }
            // Ten awake minutes.
            library.heartbeats[game.id]?.awakeAtStart? -= 600
            library.stop(game.id, force: true)
            #expect(await fake.wait { isIdle(game) })
            let played = try #require(library.game(game.id))
            #expect(played.knownGood?.settings.direct3DBackend == .dxmt)
            #expect(played.settings.direct3DBackend == .dxvk && !played.isKnownGood)
            #expect(abs(played.totalPlaytime - 600) < 10)
        }

        @Test func lastPlayedIsWhenTheGameEnded() async throws {
            let (steam, game) = try fake.addSteam()
            library.play(steam.id)
            #expect(await fake.wait { isRunning(steam) })
            try fake.logOn(steam)
            library.play(game.id)
            #expect(await fake.wait { isRunning(game) })
            let started = try #require(library.game(game.id)?.lastPlayedAt)
            try await Task.sleep(for: .milliseconds(300))
            library.stop(game.id, force: true)
            #expect(await fake.wait { isIdle(game) })
            let ended = try #require(library.game(game.id)?.lastPlayedAt)
            #expect(ended >= started + 0.3)
            // Quitting Steam afterwards leaves the game the last one played.
            library.stop(steam.id, force: true)
            #expect(await fake.wait { isIdle(steam) })
            #expect(try #require(library.game(steam.id)?.lastPlayedAt) < started)
        }

        @Test func aCrashKeepsTheEarlierKnownGood() throws {
            let game = try fake.addGame("Crash")
            func play(_ backend: Direct3DBackend, exit: Int32, stopped: Bool = false, seconds: TimeInterval = 400) -> Direct3DBackend? {
                library.update(game.id) { $0.settings.direct3DBackend = backend }
                library.recordSession(PlaySession(start: Date(), duration: seconds, exitCode: exit, wasStopped: stopped), for: game.id)
                return library.game(game.id)?.knownGood?.settings.direct3DBackend
            }
            #expect(play(.wined3d, exit: 3, seconds: 100) == nil)
            #expect(play(.wined3d, exit: 3) == .wined3d)
            #expect(play(.dxmt, exit: 0) == .dxmt)
            #expect(play(.dxvk, exit: 3) == .dxmt)
            #expect(play(.dxvk, exit: 9, stopped: true) == .dxvk)
        }

        @Test func playtimeLeavesOutSleep() {
            let start = Date(timeIntervalSince1970: 0)
            var heartbeat = SessionHeartbeat(start: start, lastSeen: start.addingTimeInterval(9000), awakeAtStart: 100, awakeLastSeen: 1900)
            #expect(heartbeat.played == 1800)
            heartbeat.awakeAtStart = nil
            #expect(heartbeat.played == 9000)
        }

        // MARK: Library

        @Test func renamingKeepsTheOrder() throws {
            let first = try fake.addGame("Alpha"), second = try fake.addGame("Beta")
            library.update(first.id) { $0.name = "Zeta" }
            #expect(library.games.map(\.id) == [second.id, first.id])
        }

        @Test func reportsGamesItCantRead() throws {
            let game = try fake.addGame("Damaged")
            let broken = Data("{ nope".utf8)
            try broken.write(to: game.manifestURL)
            library.load()
            #expect(library.game(game.id) == nil)
            #expect(library.alert?.message.contains(game.id.uuidString) == true)
            #expect(try Data(contentsOf: game.manifestURL) == broken)
        }

        @Test func countsGamesThatFollowTheDefaultEngine() throws {
            let (steam, game) = try fake.addSteam()
            var other = try fake.addGame("Other")
            other.engineName = "Elsewhere"
            library.save(other)
            let engine = try #require(library.engines.engine(named: "Fake"))
            library.engines.defaultEngineName = "Fake"
            #expect(Set(library.games(using: engine).map(\.id)) == [steam.id, game.id])
        }

        @Test func aBadWinetricksDownloadKeepsTheOldScript() throws {
            try RuntimeManager.installWinetricks("w_metadata old")
            #expect(throws: URLError.self) { try RuntimeManager.installWinetricks("<html>Not found</html>") }
            #expect(try String(contentsOf: Paths.tools.appendingPathComponent("winetricks"), encoding: .utf8) == "w_metadata old")
        }

        // MARK: Staying quick

        private func onDisk(_ game: Game) throws -> String {
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: game.manifestURL)) as? [String: Any]
            return saved?["arguments"] as? String ?? ""
        }

        @Test func typingSavesOnceItPauses() async throws {
            let game = try fake.addGame("Typed")
            for text in ["-w", "-wi", "-win"] { library.binding(game.id, \.arguments, default: "").wrappedValue = text }
            #expect(library.game(game.id)?.arguments == "-win")
            #expect(try onDisk(game) == "")
            #expect(await fake.wait { (try? onDisk(game)) == "-win" })
            library.binding(game.id, \.arguments, default: "").wrappedValue = "-full"
            library.flushEdits()
            #expect(try onDisk(game) == "-full")
        }

        @Test func anEditDoesntBringBackARemovedGame() async throws {
            let game = try fake.addGame("Gone")
            library.edit(game.id) { $0.arguments = "-late" }
            try #require(library.remove(game))
            try await Task.sleep(for: .milliseconds(600))
            #expect(!game.directory.exists)
        }

        @Test func artworkIsKeptAndRemadeWithTheIcon() async throws {
            let game = try fake.addGame("Art")
            func icon(_ color: NSColor) -> NSImage {
                NSImage(size: NSSize(width: 64, height: 64), flipped: false) { color.setFill(); $0.fill(); return true }
            }
            library.setIcon(icon(.red), for: game.id)
            #expect(await fake.wait { library.palettes[game.id] != nil && game.artworkCacheURL.exists })
            let red = library.palettes[game.id]
            let kept = try Data(contentsOf: game.artworkCacheURL)

            let again = GameLibrary(engines: library.engines, runtime: library.runtime)
            await again.artworkTask?.value
            #expect(again.icons[game.id] != nil && again.backdrops[game.id] != nil && again.palettes[game.id] != nil)
            #expect(try Data(contentsOf: game.artworkCacheURL) == kept)

            library.setIcon(icon(.blue), for: game.id)
            #expect(await fake.wait { library.palettes[game.id] != red })
            #expect(await fake.wait { (try? Data(contentsOf: game.artworkCacheURL)) != kept })
        }

        @Test func noticesGamesSteamInstallsAndRemoves() async throws {
            let (steam, _) = try fake.addSteam()
            let steamapps = steam.driveC.appendingPathComponent("Program Files (x86)/Steam/steamapps")
            #expect(await fake.wait { library.folderWatchers.count >= 2 })
            try makeFile("common/kart/kart.exe", in: steamapps)
            let manifest = try makeFile("appmanifest_9.acf", in: steamapps, contents: Data(#"""
            "AppState" { "appid" "9" "name" "Kart" "StateFlags" "4" "installdir" "kart" }
            """#.utf8))
            #expect(await fake.wait(15) { library.shownGames.contains { $0.steamAppID == 9 } })
            try FileManager.default.removeItem(at: manifest)
            #expect(await fake.wait(15) { !library.shownGames.contains { $0.steamAppID == 9 } })
        }

        @Test func steamsFirstTimeSetupRunsOnceUntilItChanges() async throws {
            let (steam, game) = try fake.addSteam()
            let folder = try #require(game.executableURL?.deletingLastPathComponent())
            func write(_ value: String) throws {
                try makeFile("installscript.vdf", in: folder, contents: Data(#"""
                "installscript" { "registry" { "HKEY_LOCAL_MACHINE\\Software\\Racer" { "string" { "path" "\#(value)" } } } }
                """#.utf8))
            }
            func imports() -> Int { fake.calls(steam).filter { $0.hasPrefix("regedit") }.count }
            library.play(steam.id)
            #expect(await fake.wait { isRunning(steam) })
            try fake.logOn(steam)
            func launch() async {
                library.play(game.id)
                #expect(await fake.wait { isRunning(game) })
                // The fake Steam and game share one marker, so end only the game's own record of the run.
                if let run = library.activities[game.id] { library.end(run) }
            }
            try write("one")
            await launch()
            let first = imports()
            await launch()
            #expect(imports() == first)
            try write("two")
            await launch()
            #expect(imports() == first + 1)
            library.stop(steam.id, force: true)
            #expect(await fake.wait(12) { isIdle(steam) })
        }

        // MARK: Shared prefixes

        private func addGuest(_ name: String, exe: String, in owner: Game) throws -> Game {
            var guest = Game(name: name)
            guest.externalPrefixPath = owner.prefixURL.path
            guest.executablePath = try makeFile("drive_c/Games/\(name)/\(exe)", in: owner.prefixURL).path
            library.save(guest)
            return guest
        }

        @Test func stoppingAGameSparesOneWithTheSameFileName() async throws {
            let owner = try fake.addGame("Launcher")
            let twin = try addGuest("Twin", exe: "LAUNCHER.exe", in: owner)
            library.play(owner.id)
            library.play(twin.id)
            #expect(await fake.wait { isRunning(owner) && isRunning(twin) })
            library.stop(twin.id)
            try await Task.sleep(for: .milliseconds(500))
            #expect(!fake.calls(owner).contains { $0.hasPrefix("taskkill") || $0 == "killed" })
            #expect(isRunning(owner))
            try FileManager.default.removeItem(at: owner.prefixURL.appendingPathComponent("running"))
            #expect(await fake.wait(12) { isIdle(owner) && isIdle(twin) })
        }

        @Test func stoppingInASharedPrefixEndsTheSessionAtOnce() async throws {
            let owner = try fake.addGame("Owner")
            let guest = try addGuest("Guest", exe: "guest.exe", in: owner)
            library.play(guest.id)
            #expect(await fake.wait { isRunning(guest) })
            library.stop(guest.id)
            #expect(await fake.wait(2) { isIdle(guest) })
            #expect(library.game(guest.id)?.lastSession?.wasStopped == true)
        }

        @Test func aBorrowerCanGoWhileTheOwnerRuns() async throws {
            let owner = try fake.addGame("Owner")
            let guest = try addGuest("Guest", exe: "guest.exe", in: owner)
            library.states[owner.id] = .running(since: Date())
            #expect(library.activeUser(of: guest) == nil)
            library.states[owner.id] = nil
            // The other way round, the prefix would be pulled from under the guest.
            library.states[guest.id] = .running(since: Date())
            #expect(library.activeUser(of: owner)?.id == guest.id)
            #expect(!library.remove(owner) && owner.prefixURL.exists)
        }

        @Test func recognisesEnginesBehindALink() throws {
            let elsewhere = try temporaryFolder()
            let loader = try makeFile("Linked/wswine.bundle/bin/wine", in: elsewhere)
            try FileManager.default.createSymbolicLink(at: Paths.engines.appendingPathComponent("Linked"), withDestinationURL: elsewhere.appendingPathComponent("Linked"))
            let roots = WineProcesses.programRoots()
            #expect(WineProcesses.isOurs(loader.path, roots: roots))
            #expect(WineProcesses.isOurs(Paths.engines.appendingPathComponent("Fake/wswine.bundle/bin/wine").path, roots: roots))
            #expect(!WineProcesses.isOurs("/Applications/Other.app/wswine.bundle/bin/wine", roots: roots))
        }

        /// CrossOver 23 and 24 run programs from links to their loader in a temporary folder.
        @Test func recognisesEnginesBehindTemporaryLinks() async throws {
            let prefix = try temporaryFolder().appendingPathComponent("prefix"), game = prefix.appendingPathComponent("drive_c/Game")
            let ours = try await fake.startProgram(#"C:\Game\Game.exe"#, in: prefix)
            // In the same prefix, but with another app's engine.
            let other = try await fake.startProgram(#"C:\Game\Game.exe"#, in: prefix, loader: "/Applications/Other.app/bin/wine")
            defer { ours.terminate(); other.terminate() }
            #expect(await fake.wait { ours.isRunning && other.isRunning })
            #expect(await WineProcesses.running(in: prefix, from: game).map(\.pid) == [ours.processIdentifier])
        }

        // MARK: Steam

        @Test func startsOnceSteamHasSignedIn() async throws {
            let (steam, game) = try fake.addSteam()
            // What used to hang: the first registry query starts a server that outlives it.
            try makeFile("slowserver", in: steam.prefixURL)
            library.play(game.id)
            #expect(await fake.wait { library.state(of: game.id) == .preparing("Waiting for Steam…") && isRunning(steam) })
            try await Task.sleep(for: .milliseconds(700))
            #expect(!isRunning(game))
            try fake.logOn(steam)
            #expect(await fake.wait { isRunning(game) })
            #expect(library.alert == nil)
            library.stop(steam.id, force: true)
            #expect(await fake.wait(12) { isIdle(steam) && isIdle(game) })
        }

        @Test func knowsWhenSteamHasNoWindow() async throws {
            let (steam, game) = try fake.addSteam()
            #expect(await !library.isSteamHidden(steam.id))
            library.update(steam.id) { $0.arguments = "-no-cef-sandbox" }
            library.play(game.id)
            #expect(await fake.wait { isRunning(steam) })
            #expect(await fake.wait { fake.calls(steam).contains { $0.hasSuffix("Steam.exe -silent -no-cef-sandbox") } })
            // Its processes are gone, but notwindows waits a little to be sure.
            #expect(await !library.isSteamHidden(steam.id))
            let client = try await fake.startProgram(#"C:\Program Files (x86)\Steam\Steam.exe"#, in: steam.prefixURL)
            defer { client.terminate() }
            #expect(await library.isSteamHidden(steam.id))
            let saved = try JSONDecoder().decode(SessionHeartbeat.self, from: Data(contentsOf: steam.heartbeatURL))
            #expect(saved.startedHidden == true)
            library.stop(game.id)
            #expect(await library.isSteamHidden(steam.id))
            library.stop(steam.id, force: true)
            #expect(await fake.wait { isIdle(steam) })
            #expect(await !library.isSteamHidden(steam.id))
            library.play(steam.id)
            #expect(await fake.wait { isRunning(steam) })
            #expect(await fake.wait { fake.calls(steam).last?.hasSuffix("Steam.exe -no-cef-sandbox") == true })
            // Its window is on the way.
            #expect(await !library.isSteamHidden(steam.id))
            library.heartbeats[steam.id]?.start -= 30
            #expect(await library.isSteamHidden(steam.id))
            library.stop(steam.id)
            // Its window closes before it does.
            #expect(isRunning(steam))
            #expect(await !library.isSteamHidden(steam.id))
            client.terminate()
            #expect(await fake.wait { isIdle(steam) })
        }

        @Test func closingSteamCancelsTheWaitingGame() async throws {
            let (steam, game) = try fake.addSteam()
            library.play(game.id)
            #expect(await fake.wait { isRunning(steam) })
            library.stop(steam.id)
            #expect(await fake.wait { isIdle(game) })
            #expect(library.alert?.title == "Steam was closed")
            #expect(!fake.calls(steam).contains { $0.contains("racer.exe") })
        }

        @Test func cancellingAWaitingGameLeavesSteamRunning() async throws {
            let (steam, game) = try fake.addSteam()
            library.play(game.id)
            #expect(await fake.wait { isRunning(steam) })
            library.stop(game.id)
            #expect(isIdle(game))
            try fake.logOn(steam)
            try await Task.sleep(for: .seconds(1))
            #expect(isIdle(game) && isRunning(steam))
            library.stop(steam.id, force: true)
            #expect(await fake.wait { isIdle(steam) })
        }

        @Test func clearsASignInLeftByAKilledSteam() async throws {
            let (steam, _) = try fake.addSteam()
            try makeFile("user.reg", in: steam.prefixURL, contents: Data(SteamSignInTests.registry(user: "0210b7e9").utf8))
            library.play(steam.id)
            #expect(await fake.wait { isRunning(steam) })
            #expect(fake.calls(steam).contains("cleared"))
            library.stop(steam.id, force: true)
            #expect(await fake.wait { isIdle(steam) })
        }

        @Test func fallsBackToTheRegistryAndGivesUpInTime() async throws {
            let (steam, game) = try fake.addSteam()
            library.steamSignInTimeout = 1
            library.play(game.id)
            #expect(await fake.wait { library.alert?.title == "Steam isn't signed in" })
            #expect(isIdle(game) && isRunning(steam))

            library.alert = nil
            library.steamSignInTimeout = 20
            try makeFile("activeuser", in: steam.prefixURL)
            library.play(game.id)
            #expect(await fake.wait(12) { isRunning(game) })
            library.stop(steam.id, force: true)
            #expect(await fake.wait(12) { isIdle(steam) && isIdle(game) })
        }

        @Test func steamScansNeverDeleteGames() throws {
            let (steam, game) = try fake.addSteam()
            library.update(game.id) { $0.totalPlaytime = 3600 }
            func scan(_ apps: [SteamInstalledApp], known: Set<Int>) {
                library.applySteamScan(apps.map { ($0, nil) }, knownAppIDs: known, launcherID: steam.id, announce: false)
            }
            let folder = URL(fileURLWithPath: game.installDirectory!, isDirectory: true)
            // Updating, or a manifest that can't be read just now.
            scan([SteamInstalledApp(appID: 7, name: "Racer", installDirectory: folder, isFullyInstalled: false)], known: [7])
            #expect(library.game(game.id)?.libraryStatus == .shown)
            scan([], known: [7])
            #expect(library.game(game.id)?.libraryStatus == .shown)
            // Uninstalled, or its drive is unplugged.
            scan([], known: [])
            #expect(library.game(game.id)?.libraryStatus == .uninstalled)
            #expect(game.manifestURL.exists && !library.shownGames.contains { $0.id == game.id })
            scan([SteamInstalledApp(appID: 7, name: "Racer", installDirectory: folder, isFullyInstalled: true)], known: [7])
            #expect(library.game(game.id)?.libraryStatus == .shown)
            #expect(library.game(game.id)?.totalPlaytime == 3600)
            // Hidden stays hidden.
            library.setHidden(true, for: game.id)
            scan([], known: [])
            scan([], known: [7])
            #expect(library.game(game.id)?.libraryStatus == .hidden)
            // A half-downloaded new game waits.
            scan([SteamInstalledApp(appID: 8, name: "New", installDirectory: folder, isFullyInstalled: false)], known: [7, 8])
            #expect(library.steamGames(of: steam.id).count == 1)
        }

        @Test func startsWhatSteamStarts() async throws {
            let (steam, game) = try fake.addSteam()
            let root = "drive_c/Program Files (x86)/Steam/"
            try FileManager.default.removeItem(at: #require(game.executableURL))
            try makeFile(root + "steamapps/common/racer/bin/start.exe", in: steam.prefixURL)
            // The likelier one by its name and size.
            try makeFile(root + "steamapps/common/racer/Racer64.exe", in: steam.prefixURL, contents: Data(count: 3_000_000))
            try makeFile(root + "steamapps/appmanifest_7.acf", in: steam.prefixURL,
                         contents: Data(#""AppState" { "appid" "7" "name" "Racer" "installdir" "racer" "StateFlags" "4" }"#.utf8))
            let info: VDF.Value = .object([("config", .object([("launch", .object([("0", .object([("executable", .string(#"bin\start.exe"#))]))]))]))])
            try makeFile(root + "appcache/appinfo/appinfo_c3.vdf", in: steam.prefixURL, contents: TestAppInfo.build(magic: 0x0756_442A, apps: [(7, info)]))
            library.syncSteamLibrary(steam.id, announce: false)
            #expect(await fake.wait { library.game(game.id)?.executableURL?.exists == true })
            #expect(library.game(game.id)?.executableURL?.lastPathComponent == "start.exe")
        }

        // MARK: Imports

        @Test func importsCantReachOutsideTheGame() throws {
            let game = try fake.addGame("Import")
            let outside = try makeFile("drive_c/victim.ini", in: game.prefixURL, contents: Data("[a]\nb=1\n".utf8))
            var source = Game(name: "Import", executablePath: "/x/Import.exe")
            func edit(_ file: String, value: String = "2") -> IniEdit { IniEdit(setting: IniSetting(file: file, section: "a", key: "b", value: value)) }
            source.settings.iniEdits = [edit(#"%INSTALLDIR%\..\..\victim.ini"#), edit(#"%INSTALLDIR%\.zshrc"#),
                                        edit(#"%INSTALLDIR%\ok.ini"#, value: "2\nevil=1"), edit(#"%INSTALLDIR%\ok.ini"#)]
            source.settings.environment = ["DYLD_INSERT_LIBRARIES", "path", "WINEPREFIX", "WINEDLLPATH_DXMT", "DXVK_HUD"].map { EnvironmentVariable(key: $0, value: "x") }
            let shared = SharedSettings(game: source, winetricks: ["annihilate", "--force", "/tmp/x.verb", "vcrun2022"])
            let review = library.review(shared, for: game.id)
            library.importSettings(shared, into: game.id)
            let settings = try #require(library.game(game.id)).settings
            #expect(settings.environment.map(\.key) == ["DXVK_HUD"])
            #expect(settings.iniEdits.map(\.setting) == [edit(#"%INSTALLDIR%\ok.ini"#).setting])
            #expect(review.winetricks == ["vcrun2022"])
            #expect(review.rejected.count == 10)
            #expect(try String(contentsOf: outside, encoding: .utf8) == "[a]\nb=1\n")
        }

        @Test func iniPathsStayInTheirFolder() throws {
            let game = try fake.addGame("Paths")
            let folder = try #require(game.installFolder)
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("out"), withDestinationURL: FileManager.default.homeDirectoryForCurrentUser)
            #expect(game.path(forWindowsPath: #"%INSTALLDIR%\..\x.ini"#) == nil)
            #expect(game.path(forWindowsPath: #"%INSTALLDIR%\out\x.ini"#) == nil)
            #expect(game.path(forWindowsPath: #"%INSTALLDIR%\new\x.ini"#)?.lastPathComponent == "x.ini")
        }
    }
}

struct ProcessRunnerTests {
    @Test func returnsWhileAChildStillHoldsThePipe() async throws {
        let start = Date()
        let output = try await ProcessRunner.output(URL(fileURLWithPath: "/bin/sh"), ["-c", "sleep 5 & echo hello"])
        #expect(output == "hello\n")
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func timesOutAndKeepsLongOutputWhole() async throws {
        let start = Date()
        await #expect(throws: ProcessRunner.Failure.self) {
            try await ProcessRunner.output(URL(fileURLWithPath: "/bin/sleep"), ["5"], timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(start) < 3)
        let long = try await ProcessRunner.output(URL(fileURLWithPath: "/usr/bin/seq"), ["200000"])
        #expect(long.hasSuffix("\n200000\n") && long.split(separator: "\n").count == 200_000)
    }
}

struct WineProcessTests {
    private func process(_ arguments: String...) -> WineProcess {
        WineProcess(pid: 1, program: "/E/wine", arguments: arguments, prefix: "/L/notwindows/Games/ID/prefix")
    }

    @Test func matchesOnlyProgramsInTheGamesFolder() {
        let drive = "/L/notwindows/Games/ID/prefix/drive_c"
        let games = URL(fileURLWithPath: drive + "/Games")
        #expect(process(drive + "/Games/foo.exe").runs(from: games))
        #expect(process(#"C:\GAMES\sub\foo.exe"#, "-x").runs(from: games))
        #expect(process("start", "/wait", "/unix", drive + "/Games/run.bat").runs(from: games))
        // Every managed prefix's path contains "/Games/".
        #expect(!process(drive + "/Other/bar.exe").runs(from: games))
        #expect(!process(#"C:\windows\system32\services.exe"#).runs(from: games))
        #expect(!process(#"C:\Games2\foo.exe"#).runs(from: games))
        #expect(process(#"C:\foo.exe"#).runs(from: URL(fileURLWithPath: drive + "/foo.exe")))
    }

    @Test func readsArgumentsAndPrefix() {
        var bytes = withUnsafeBytes(of: Int32(2)) { Array($0) }
        bytes += Array("/E/wine\0\0\0C:\\a.exe\0-x\0HOME=/h\0WINEPREFIX=/P q\0".utf8)
        let parsed = WineProcesses.parse(bytes, pid: 9, program: "/E/wine")
        #expect(parsed == WineProcess(pid: 9, program: "/E/wine", arguments: [#"C:\a.exe"#, "-x"], prefix: "/P q"))
        #expect(WineProcesses.parse(withUnsafeBytes(of: Int32(1)) { Array($0) } + Array("/bin/ls\0ls\0HOME=/h\0".utf8), pid: 9, program: "/bin/ls") == nil)
    }
}

struct SteamSignInTests {
    static func registry(user: String) -> String {
        #"""
        [Software\\Valve\\Steam\\ActiveProcess] 1798304353
        #time=1dd955a6effcdae
        "ActiveUser"=dword:\#(user)
        "pid"=dword:00000020

        [Software\\Valve\\Steam\\Apps\\7] 1798307747
        """#
    }

    @Test func readsOnlyThisRunsSignIn() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let start = try #require(formatter.date(from: "2026-12-26 21:54:28"))
        let old = "[2026-12-26 20:00:00] [Logged On, 4, 3] [U:1:1] processing complete\r\n"
        let connecting = "[2026-12-26 21:54:31] [Logging On, 4, 0] [U:1:1] LogOn()\r\n"
        let on = "[2026-12-26 21:54:33] [Logged On, 4, 3] [U:1:1] processing complete\r\n[2026-12-26 21:54:34] \r\n"
        let off = "[2026-12-26 22:10:00] [Logged Off, 4, 0] [U:1:1] ConnectionDisconnected\r\n"
        #expect(SteamSignIn.status(since: start, log: old) == nil)
        #expect(SteamSignIn.status(since: start, log: old + connecting) == false)
        #expect(SteamSignIn.status(since: start, log: old + connecting + on) == true)
        #expect(SteamSignIn.status(since: start, log: old + connecting + on + off) == false)
    }

    @Test func findsAStaleUser() {
        #expect(SteamSignIn.hasUser(inRegistry: Self.registry(user: "0210b7e9")))
        #expect(!SteamSignIn.hasUser(inRegistry: Self.registry(user: "00000000")))
        #expect(!SteamSignIn.hasUser(inRegistry: "[Software\\\\Other] 1\n"))
    }
}
