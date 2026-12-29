import Foundation

/// What a static look at a game's executable and folder tells us.
struct ExecutableReport: Equatable {
    enum GameEngine: String, CaseIterable {
        case unity = "Unity", unreal = "Unreal Engine", source = "Source", gameMaker = "GameMaker", renPy = "Ren'Py", rpgMaker = "RPG Maker"
        case gamebryo = "Gamebryo", creation = "Creation Engine", renderWare = "RenderWare", idTech = "id Tech", cryEngine = "CryEngine"
    }

    var is64Bit = false
    var imports: Set<String> = []
    var isDotNet = false
    var productName: String?
    var companyName: String?
    var engine: GameEngine?
    /// The engine's version or flavour, e.g. "4" for Unreal Engine 4 or "2021.3 · IL2CPP" for Unity.
    var engineDetail: String?
    var antiCheat: [String] = []
    var hasSteamAPI = false
    /// Only measured for 32-bit executables.
    var x87: X87Usage?
    /// Wrapped in SteamStub DRM, which only lets the game start while Steam is running and signed in.
    var hasSteamStub = false
    /// When the executable is a launcher, the game executable next to it.
    var launcherTarget: String?

    var engineLabel: String? {
        guard let engine else { return nil }
        return [engine.rawValue, engineDetail].compactMap { $0 }.joined(separator: " ")
    }

    var directXLabel: String? {
        if imports.contains("d3d12.dll") { return "DirectX 12" }
        if imports.contains("d3d11.dll") { return "DirectX 11" }
        if imports.contains("d3d10.dll") || imports.contains("d3d10_1.dll") || imports.contains("d3d10core.dll") { return "DirectX 10" }
        if imports.contains("d3d9.dll") { return "DirectX 9" }
        if imports.contains("d3d8.dll") { return "DirectX 8" }
        if imports.contains("ddraw.dll") { return "DirectDraw" }
        if imports.contains("vulkan-1.dll") { return "Vulkan" }
        if imports.contains("opengl32.dll") { return "OpenGL" }
        return nil
    }

    func imports(prefix: String) -> [String] { imports.filter { $0.hasPrefix(prefix) }.sorted() }
}

/// What deciding whether an action is already in place needs to know beyond the game itself.
struct CompatState {
    var installedVerbs: Set<String> = []
    /// The engine the game runs with: its own, its Steam launcher's, or the default.
    var engineName: String?
    /// Installed engines, newest first.
    var installedEngines: [String] = []
    /// The main display's size in points, for %SCREEN_WIDTH% and %SCREEN_HEIGHT%.
    var screenSize: CGSize?

    func expand(_ value: String) -> String {
        guard let screenSize else { return value }
        return value.replacingOccurrences(of: "%SCREEN_WIDTH%", with: String(Int(screenSize.width)), options: .caseInsensitive)
            .replacingOccurrences(of: "%SCREEN_HEIGHT%", with: String(Int(screenSize.height)), options: .caseInsensitive)
    }

    /// The installed engine an engine choice lands on.
    func engine(for choice: EngineChoice) -> String? {
        switch choice {
        case .named(let name): installedEngines.contains(name) ? name : nil
        case .family(let family): installedEngines.first { EngineFamily(engineName: $0) == family }
        }
    }
}

/// A specific Wine engine, or the newest installed one of a family.
enum EngineChoice: Hashable {
    case named(String)
    case family(EngineFamily)

    var title: String {
        switch self {
        case .named(let name): Engine.displayName(for: name)
        case .family(let family): family.title
        }
    }

    func matches(_ engineName: String) -> Bool {
        switch self {
        case .named(let name): engineName == name
        case .family(let family): EngineFamily(engineName: engineName) == family
        }
    }
}

/// A single change notwindows can make to a game.
enum CompatAction: Hashable {
    case renderer(Direct3DBackend)
    case direct3D9(Direct3D9Backend)
    case cncDDraw(Bool)
    case wineRosetta(Bool)
    case windowsVersion(WindowsVersion)
    case esync(Bool)
    case msync(Bool)
    case keepMono
    case dllOverride(name: String, mode: DLLOverrideMode)
    case environment(key: String, value: String)
    case argument(String)
    case winetricks(String)
    case rename(String)
    case rosettaX87(Bool)
    /// A path relative to the game's install folder.
    case executable(String)
    case advertiseAVX(Bool)
    case retina(Bool)
    case vulkanDriver(VulkanDriver)
    case engine(EngineChoice)
    case iniSetting(IniSetting)

    /// Short "what changes" label for the review sheet.
    var title: String {
        switch self {
        case .renderer(let b): "Direct3D 10/11/12 → \(b.title)"
        case .direct3D9(let b): "Direct3D 8/9 → \(b.title)"
        case .cncDDraw(let on): "cnc-ddraw \(on ? "on" : "off")"
        case .wineRosetta(let on): "WineRosetta \(on ? "on" : "off")"
        case .windowsVersion(let v): "Windows version → \(v.title)"
        case .esync(let on): "ESync \(on ? "on" : "off")"
        case .msync(let on): "MSync \(on ? "on" : "off")"
        case .keepMono: "Keep Wine Mono enabled"
        case .dllOverride(let name, let mode): "DLL override \(name) → \(mode.title)"
        case .environment(let key, let value): "Set \(key)=\(value)"
        case .argument(let arg): "Launch argument \(arg)"
        case .winetricks(let verb): "Install \(verb) (winetricks)"
        case .rename(let name): "Rename to “\(name)”"
        case .rosettaX87(let on): "rosettax87 \(on ? "on" : "off")"
        case .executable(let path): "Start \(Self.fileName(path))"
        case .advertiseAVX(let on): "Advertise AVX \(on ? "on" : "off")"
        case .retina(let on): "Retina mode \(on ? "on" : "off")"
        case .vulkanDriver(let driver): "Vulkan driver → \(driver.title)"
        case .engine(let choice): "Wine engine → \(choice.title)"
        case .iniSetting(let ini):
            "\(ini.fileName): \(ini.key) = " + ini.value.replacingOccurrences(of: "%SCREEN_WIDTH%", with: "screen width", options: .caseInsensitive)
                .replacingOccurrences(of: "%SCREEN_HEIGHT%", with: "screen height", options: .caseInsensitive)
        }
    }

    static func fileName(_ path: String) -> String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    var symbol: String {
        switch self {
        case .renderer, .direct3D9, .cncDDraw, .retina, .vulkanDriver: "display"
        case .wineRosetta, .esync, .msync, .rosettaX87, .advertiseAVX: "gauge.with.dots.needle.67percent"
        case .windowsVersion, .keepMono: "macwindow"
        case .dllOverride: "puzzlepiece.extension"
        case .environment: "terminal"
        case .argument: "text.cursor"
        case .winetricks: "wand.and.stars"
        case .rename: "character.cursor.ibeam"
        case .executable: "play.rectangle"
        case .engine: "wineglass"
        case .iniSetting: "doc.badge.gearshape"
        }
    }

    var needsInstall: Bool { if case .winetricks = self { true } else { false } }

    /// True when the game's current settings already match.
    func isSatisfied(by game: Game, state: CompatState) -> Bool {
        let s = game.settings
        switch self {
        case .renderer(let b): return s.direct3DBackend == b
        case .direct3D9(let b): return s.direct3D9Backend == b
        case .cncDDraw(let on): return s.cncDDraw == on
        case .wineRosetta(let on): return s.wineRosetta == on
        case .windowsVersion(let v): return s.windowsVersion == v
        case .esync(let on): return s.esync == on
        case .msync(let on): return s.msync == on
        case .keepMono: return !s.skipMono
        case .dllOverride(let name, let mode):
            return s.dllOverrides.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame && $0.mode == mode }
        case .environment(let key, let value):
            return s.environment.contains { $0.key == key && $0.value == value }
        case .argument(let arg):
            return CommandLineSplitter.split(game.arguments).contains(arg)
        case .winetricks(let verb):
            return state.installedVerbs.contains(verb)
        case .rename(let name):
            return game.name == name
        case .rosettaX87(let on):
            return s.rosettaX87 == on
        case .executable(let path):
            guard let current = game.executableURL, let target = game.installFile(path) else { return false }
            return current.standardizedFileURL.path.lowercased() == target.standardizedFileURL.path.lowercased()
        case .advertiseAVX(let on):
            return s.advertiseAVX == on
        case .retina(let on):
            return s.retinaMode == on
        case .vulkanDriver(let driver):
            return s.vulkanDriver == driver
        case .engine(let choice):
            return state.engineName.map(choice.matches) ?? false
        case .iniSetting(let ini):
            guard let file = game.path(forWindowsPath: ini.file) else { return false }
            guard file.exists else {
                return s.iniEdits.contains { $0.isPending && $0.setting.targets(ini) && $0.setting.value == ini.value }
            }
            return IniEditor.value(in: file, section: ini.section, key: ini.key) == state.expand(ini.value)
        }
    }

    /// Whether `apply` can do anything right now. An engine that isn't installed has to be installed first.
    func isAvailable(state: CompatState) -> Bool {
        switch self {
        case .engine(let choice): state.engine(for: choice) != nil
        default: true
        }
    }

    /// What the change touches, when the title doesn't say.
    func detail(for game: Game, state: CompatState) -> String? {
        switch self {
        case .executable where !isSatisfied(by: game, state: state):
            return game.executableURL.map { "Instead of \($0.lastPathComponent)" }
        case .engine(let choice) where !isAvailable(state: state):
            return "\(choice.title) isn't installed yet."
        case .iniSetting(let ini):
            guard let file = game.path(forWindowsPath: ini.file) else { return nil }
            // The prefix's Documents is a link to the Mac's, which makes for a much shorter path.
            let path = (file.resolvingSymlinksInPath().path as NSString).abbreviatingWithTildeInPath
            let value = state.expand(ini.value) == ini.value ? "" : "\(state.expand(ini.value)), "
            return file.exists ? "\(value)[\(ini.section)] in \(path)"
                : "\(path) doesn't exist yet. The game creates it on its first run, and the change is made before the next one."
        default:
            return nil
        }
    }

    func apply(to game: inout Game, state: CompatState = CompatState()) {
        switch self {
        case .renderer(let b): game.settings.direct3DBackend = b
        case .direct3D9(let b): game.settings.direct3D9Backend = b
        case .cncDDraw(let on): game.settings.cncDDraw = on
        case .wineRosetta(let on): game.settings.wineRosetta = on
        case .windowsVersion(let v): game.settings.windowsVersion = v
        case .esync(let on): game.settings.esync = on
        case .msync(let on): game.settings.msync = on
        case .keepMono: game.settings.skipMono = false
        case .dllOverride(let name, let mode):
            game.settings.dllOverrides.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            game.settings.dllOverrides.append(DLLOverride(name: name, mode: mode))
        case .environment(let key, let value):
            guard ImportSafety.allowsVariable(key) else { return }
            game.settings.environment.removeAll { $0.key == key }
            game.settings.environment.append(EnvironmentVariable(key: key, value: value))
        case .argument(let arg):
            let quoted = arg.contains(" ") ? "\"\(arg)\"" : arg
            game.arguments = game.arguments.trimmingCharacters(in: .whitespaces).isEmpty ? quoted : game.arguments + " " + quoted
        case .winetricks:
            break
        case .rename(let name):
            game.name = name
        case .rosettaX87(let on):
            game.settings.rosettaX87 = on
        case .executable(let path):
            guard let target = game.installFile(path) else { return }
            game.executablePath = target.path
            game.workingDirectory = nil
            // Registry settings may be scoped to the executable's name, so write them again for the new one.
            game.appliedRegistryFingerprint = nil
        case .advertiseAVX(let on):
            game.settings.advertiseAVX = on
        case .retina(let on):
            game.settings.retinaMode = on
        case .vulkanDriver(let driver):
            game.settings.vulkanDriver = driver
        case .engine(let choice):
            if let name = state.engine(for: choice) { game.engineName = name }
        case .iniSetting(let ini):
            guard ImportSafety.allows(ini) else { return }
            // The file itself is written by GameLibrary, which also retries edits whose file doesn't exist yet.
            game.settings.iniEdits.removeAll { $0.setting.targets(ini) }
            game.settings.iniEdits.append(IniEdit(setting: ini))
        }
    }
}

enum CompatSource: Hashable {
    case executable
    case macRules
    /// A rule from the Mac rules database, by its name.
    case macRule(String)
    case protonFixes(file: String)
    case lutris(slug: String)
    /// The Windows Steam client's launch options for the game.
    case steamAppInfo
    case pcGamingWiki(String)
    case appleGamingWiki(String)
    /// What the game's last log showed.
    case lastRun

    var title: String {
        switch self {
        case .executable: "Detected from the executable"
        case .macRules: "macOS recommendations"
        case .macRule(let name): "Mac rules: \(name)"
        case .protonFixes: "umu-protonfixes"
        case .lutris(let slug): "Lutris installer (\(slug))"
        case .steamAppInfo: "Steam's launch options"
        case .pcGamingWiki(let page): "PCGamingWiki: \(page)"
        case .appleGamingWiki(let page): "AppleGamingWiki: \(page)"
        case .lastRun: "From the last run's log"
        }
    }
}

struct CompatSuggestion: Identifiable, Hashable {
    let action: CompatAction
    let reason: String
    let source: CompatSource
    /// Pre-checked in the review sheet and applied automatically to new games.
    let recommended: Bool

    var id: String { "\(source)-\(action)" }
}

/// Something worth knowing that isn't a setting: a fix notwindows can't translate (registry edits, file patches,
/// Linux-only tweaks), or information about the game.
struct CompatNote: Identifiable, Hashable {
    enum Kind { case untranslated, info }

    let text: String
    let source: CompatSource
    var kind = Kind.untranslated
    var id: String { "\(source)-\(text)" }
}

struct CompatMatch: Hashable {
    let title: String
    let steamAppID: Int?
    let umuID: String?
    let store: String?
}

struct CompatReport {
    var executable: ExecutableReport?
    var match: CompatMatch?
    var alternatives: [CompatMatch] = []
    var protonDBTier: String?
    var suggestions: [CompatSuggestion] = []
    var notes: [CompatNote] = []
    var communitySetups: [CommunitySetups.Setup] = []
    var warnings: [String] = []
    var errors: [String] = []

    /// Drops later duplicates of the same action, so earlier, more specific sources win.
    mutating func deduplicate() {
        var seen = Set<CompatAction>()
        var conflictKeys = Set<String>()
        suggestions = suggestions.filter { suggestion in
            guard seen.insert(suggestion.action).inserted else { return false }
            let key = Self.conflictKey(suggestion.action)
            if let key { return conflictKeys.insert(key).inserted }
            return true
        }
    }

    private static func conflictKey(_ action: CompatAction) -> String? {
        switch action {
        case .renderer: "renderer"
        case .direct3D9: "d3d9"
        case .cncDDraw: "cnc"
        case .wineRosetta: "winerosetta"
        case .windowsVersion: "winver"
        case .esync: "esync"
        case .msync: "msync"
        case .dllOverride(let name, _): "dll-\(name.lowercased())"
        case .environment(let key, _): "env-\(key)"
        case .rename: "rename"
        case .rosettaX87: "x87"
        case .executable: "executable"
        case .advertiseAVX: "avx"
        case .retina: "retina"
        case .vulkanDriver: "vulkan"
        case .engine: "engine"
        case .iniSetting(let ini): "ini-\(ini.file.lowercased())-\(ini.section.lowercased())-\(ini.key.lowercased())"
        default: nil
        }
    }
}
