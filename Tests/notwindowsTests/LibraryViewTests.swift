import Foundation
import Testing
@testable import notwindows

struct GridNavigationTests {
    // Two sections, three columns: 1 2 3 / 4 5 and 6 7.
    let rows = GridNavigation.rows([[1, 2, 3, 4, 5], [6, 7]], columns: 3)

    @Test func laysOutSectionsInRows() {
        #expect(rows == [[1, 2, 3], [4, 5], [6, 7]])
        #expect(GridNavigation.columns(width: 360, minimum: 168, spacing: 24) == 2)
        #expect(GridNavigation.columns(width: 0, minimum: 168, spacing: 24) == 1)
    }

    @Test func movesLikeTheGridLooks() {
        #expect(GridNavigation.move(from: nil, .down, in: rows) == 1)
        #expect(GridNavigation.move(from: 3, .down, in: rows) == 5)
        #expect(GridNavigation.move(from: 5, .down, in: rows) == 7)
        #expect(GridNavigation.move(from: 7, .down, in: rows) == 7)
        #expect(GridNavigation.move(from: 6, .up, in: rows) == 4)
        #expect(GridNavigation.move(from: 3, .right, in: rows) == 4)
        #expect(GridNavigation.move(from: 1, .left, in: rows) == 1)
        // A game that was filtered away.
        #expect(GridNavigation.move(from: 99, .right, in: rows) == 1)
        #expect(GridNavigation.move(from: 1, .right, in: [[Int]]()) == nil)
    }
}

struct SettingsChangeTests {
    @Test func namesEveryDifference() {
        var old = GameSettings(), new = GameSettings()
        #expect(old.changes(to: new).isEmpty)
        old.environment = [EnvironmentVariable(key: "GONE", value: "1"), EnvironmentVariable(key: "SAME", value: "1")]
        new.environment = [EnvironmentVariable(key: "SAME", value: "1"), EnvironmentVariable(key: "NEW", value: "2")]
        new.direct3DBackend = .dxvk
        new.dllOverrides = [DLLOverride(name: "d3d9", mode: .native)]
        let changes = old.changes(to: new)
        #expect(changes.filter { !$0.needsAttention }.map(\.title) == ["Direct3D 10 · 11 · 12"])
        #expect(Set(changes.filter(\.needsAttention).map(\.title)) == ["DLL override d3d9", "Environment variable NEW", "Environment variable GONE"])
    }

    /// A setting added later must show up in reviews too.
    @Test func coversEverySetting() throws {
        var other = GameSettings()
        other.direct3DBackend = .dxvk; other.direct3D9Backend = .wined3d; other.cncDDraw.toggle()
        other.vulkanDriver = other.vulkanDriver == .moltenVK ? .kosmicKrisp : .moltenVK
        other.dxvkVersion = .legacy; other.dxvkAsync.toggle(); other.dxvkHUD = .fps; other.metalHUD.toggle()
        other.moltenVKFastMath.toggle(); other.frameLimit = 60; other.retinaMode.toggle(); other.fontSmoothing.toggle(); other.msync.toggle()
        other.esync.toggle(); other.advertiseAVX.toggle(); other.wineRosetta.toggle(); other.rosettaX87.toggle()
        other.commandAsControl.toggle(); other.optionAsAlt.toggle(); other.disableMFiControllers.toggle()
        other.windowsVersion = .win7; other.logLevel = .verbose; other.skipMono.toggle(); other.skipGecko.toggle()
        other.dllOverrides = [DLLOverride(name: "a", mode: .native)]
        other.environment = [EnvironmentVariable(key: "A", value: "1")]
        other.iniEdits = [IniEdit(setting: IniSetting(file: "a.ini", section: "s", key: "k", value: "v"))]
        let fields = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(GameSettings())) as? [String: Any])
        #expect(GameSettings().changes(to: other).count == fields.count)
    }
}

struct LogLineTests {
    @Test func findsErrorLines() {
        #expect(LogLines.isError(#"0530:err:module:import_dll Library SDL2.dll not found"#))
        #expect(LogLines.isError(#"0144:trace:msgbox:MSGBOX_OnInit L"Steam cannot be initialized. Closing.""#))
        #expect(LogLines.isError("wine: Unhandled page fault on read access"))
        #expect(!LogLines.isError("info:  Using feature level D3D_FEATURE_LEVEL_11_1"))
        #expect(!LogLines.isError("warn:  MakeWindowAssociation: Ignoring flags 2"))
        #expect(LogLines.errors(in: "ok\nerr:x\nok") == "err:x")
    }
}

struct UpdateTests {
    @Test(arguments: [("v0.2.0", "0.1.0", true), ("0.1.0", "0.1.0", false), ("v0.10.0", "0.9.1", true), ("v0.1.0", "0.2.0", false)])
    func comparesVersions(tag: String, current: String, isNewer: Bool) {
        #expect(AppRelease(tag_name: tag, html_url: URL(string: "https://example.com")!).isNewer(than: current) == isNewer)
    }
}

extension LibraryTests {
    @Suite(.serialized)
    @MainActor
    struct LibraryActionTests {
        let fake: FakeWine
        var library: GameLibrary { fake.library }

        init() throws { fake = try FakeWine() }

        @Test func importingCanBeUndone() throws {
            let game = try fake.addGame("Undo")
            library.update(game.id) { $0.arguments = "-mine"; $0.settings.retinaMode = true }
            var source = Game(name: "Undo", executablePath: "/x/Undo.exe")
            source.arguments = "-theirs"
            source.settings.environment = [EnvironmentVariable(key: "PATH", value: "/evil"), EnvironmentVariable(key: "OK", value: "1")]
            let shared = SharedSettings(game: source, winetricks: ["corefonts"])
            let review = library.review(shared, for: game.id)
            #expect(review.changes.map(\.title).contains("Launch arguments") && review.changes.map(\.title).contains("Environment variable OK"))
            #expect(review.rejected == ["Environment variable PATH"] && review.winetricks == ["corefonts"])
            #expect(library.game(game.id)?.arguments == "-mine")

            SettingsTransfer.apply(shared, to: game.id, installing: [], library: library)
            #expect(library.game(game.id)?.arguments == "-theirs")
            library.undoSettings(game.id)
            #expect(library.game(game.id)?.arguments == "-mine" && library.game(game.id)?.settings.retinaMode == true)
            #expect(library.game(game.id)?.settings.environment.isEmpty == true && library.settingsUndo[game.id] == nil)
        }

        @Test func offersAndMovesToANewerEngine() throws {
            func item(_ name: String) -> EngineCatalogItem { EngineCatalogItem(name: name, url: URL(string: "https://example.com")!, size: 1, isRecommended: false) }
            let engines = library.engines
            for name in ["WS12WineSikarugir10.0", "WS12WineSikarugir11.0"] {
                for tool in ["wine", "wineserver"] { try makeFile("\(name)/wswine.bundle/bin/\(tool)", in: Paths.engines) }
            }
            engines.reload()
            let old = try #require(engines.engine(named: "WS12WineSikarugir10.0")), new = try #require(engines.engine(named: "WS12WineSikarugir11.0"))
            engines.catalog = [item("WS12WineSikarugir11.0"), item("WS12WineSikarugir10.0")]
            // 11.0 is already here, so there's nothing to download for either.
            #expect(engines.update(for: old) == nil && engines.update(for: new) == nil)
            engines.catalog.insert(item("WS12WineSikarugir12.0"), at: 0)
            #expect(engines.update(for: new)?.name == "WS12WineSikarugir12.0" && engines.update(for: old) == nil)
            // Someone's own build isn't newer than everything published, and is left alone.
            for tool in ["wine", "wineserver"] { try makeFile("WS12WineSikarugirOverlay11.0_1/wswine.bundle/bin/\(tool)", in: Paths.engines) }
            engines.reload()
            #expect(engines.update(for: new)?.name == "WS12WineSikarugir12.0")
            #expect(engines.update(for: try #require(engines.engine(named: "WS12WineSikarugirOverlay11.0_1"))) == nil)
            // The same family, but an older Wine under a name that sorts later.
            for tool in ["wine", "wineserver"] { try makeFile("wine-stable-11.0/wswine.bundle/bin/\(tool)", in: Paths.engines) }
            engines.reload()
            engines.catalog.append(item("WS11Wine10.0_3"))
            #expect(engines.update(for: try #require(engines.engine(named: "wine-stable-11.0"))) == nil)
            for (name, line) in [("WS12WineSikarugir11.0_1", "WineSikarugir"), ("WS11WineCX32Bit21.2.0", "WineCX32Bit"), ("wine-staging-11.18", "wine-staging"), ("wine-devel-11.0-rc3", "wine-devel")] {
                #expect(EngineManager.line(of: name) == line)
            }

            let game = try fake.addGame("Mover"), other = try fake.addGame("Other")
            library.update(game.id) { $0.engineName = old.name }
            library.update(other.id) { $0.engineName = "Fake" }
            library.states[game.id] = .running(since: Date())
            #expect(!library.moveGames(from: old, to: new) && library.game(game.id)?.engineName == old.name)
            library.states[game.id] = nil
            #expect(library.moveGames(from: old, to: new))
            #expect(library.game(game.id)?.engineName == new.name && library.game(other.id)?.engineName == "Fake")
        }

        @Test func scopesListTheRightGames() throws {
            let (steam, game) = try fake.addSteam()
            let broken = try fake.addGame("Broken")
            try FileManager.default.removeItem(at: URL(fileURLWithPath: broken.executablePath))
            library.engines.defaultEngineName = "Fake"
            #expect(library.games(in: .steam).map(\.id) == [game.id])
            #expect(Set(library.games(in: .other).map(\.id)) == [steam.id, broken.id])
            #expect(library.games(in: .attention).map(\.id) == [broken.id])
            library.setHidden(true, for: game.id)
            #expect(library.games(in: .hidden).map(\.id) == [game.id] && library.games(in: .steam).isEmpty)
        }

        @Test func toastsWaitTheirTurn() async throws {
            library.show(Toast(symbol: "a", title: "First", detail: nil))
            library.show(Toast(symbol: "a", title: "Second", detail: nil))
            #expect(await fake.wait { library.toast?.toast.title == "First" })
            #expect(await fake.wait { library.toast?.toast.title == "Second" })
        }
    }
}
