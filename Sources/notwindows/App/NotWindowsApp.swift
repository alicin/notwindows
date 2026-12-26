import SwiftUI

enum SidebarItem: Hashable {
    case allGames, favorites, recent
    case game(UUID)

    var gameID: UUID? { if case .game(let id) = self { id } else { nil } }
}

enum AddGameMode: String, Identifiable {
    case existing, installer
    var id: String { rawValue }
}

@MainActor
@Observable
final class AppNavigation {
    var selection: SidebarItem? = .allGames
    var addGameMode: AddGameMode?
    var searchText = ""
    /// Which games All Games lists.
    var scope = LibraryScope.installed

    /// Adds dropped or opened files: executables become games, .app bundles are imported as wrappers.
    func open(_ urls: [URL], into library: GameLibrary) {
        for url in urls {
            if url.scheme == "notwindows" {
                if url.host == "open-url",
                   let link = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value {
                    library.openForwardedLink(link)
                } else if let game = library.openLaunchLink(url) {
                    selection = .game(game.id)
                }
                continue
            }
            switch url.pathExtension.lowercased() {
            case "app":
                library.importWrapper(url)
                if let game = library.games.last(where: { $0.externalPrefixPath?.hasPrefix(url.path) == true }) {
                    selection = .game(game.id)
                }
            case "exe", "msi", "bat", "lnk", "com":
                selection = .game(library.addGame(executable: url).id)
            case SharedSettings.fileExtension:
                SettingsTransfer.open(url, library: library, navigation: self)
            default:
                continue
            }
        }
    }

    func importWrapper(into library: GameLibrary) {
        guard let app = Panels.chooseFile(
            message: "Choose a Sikarugir or Wineskin wrapper to import. Its prefix stays where it is.",
            types: [.applicationBundle],
            directory: FileManager.default.urls(for: .applicationDirectory, in: .userDomainMask).first
        ) else { return }
        open([app], into: library)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var openFiles: (([URL]) -> Void)?
    var library: GameLibrary?
    private var pending: [URL] = []

    /// Before there is a window, so none opens in the other appearance first.
    func applicationWillFinishLaunching(_ notification: Notification) { Appearance.saved.apply() }

    /// Closing the window mustn't end the sessions being timed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let library, !library.busyGames.isEmpty else { return .terminateNow }
        let names = library.busyGames.map(\.name)
        let alert = NSAlert()
        alert.messageText = names.count == 1 ? "\(names[0]) is still running" : "\(names.count) games are still running"
        alert.informativeText = "\(names.count == 1 ? "" : names.formatted(.list(type: .and)) + ". ")"
            + "If you leave \(names.count == 1 ? "it" : "them") running, notwindows picks up again when you next open it. An installation in progress is best left to finish."
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Leave Running")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Task {
                await library.stopAllBeforeQuitting()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        case .alertSecondButtonReturn:
            library.saveHeartbeats()
            return .terminateNow
        default:
            return .terminateCancel
        }
    }

    /// The games played last, to start from the Dock.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let library else { return nil }
        let menu = NSMenu()
        for game in library.recentGames.prefix(5) {
            let isBusy = library.state(of: game.id).isBusy
            let item = NSMenuItem(title: isBusy ? "Stop \(game.name)" : game.name, action: #selector(playOrStop(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = game.id
            menu.addItem(item)
        }
        return menu
    }

    @objc private func playOrStop(_ item: NSMenuItem) {
        guard let library, let id = item.representedObject as? UUID else { return }
        if library.state(of: id).isBusy { library.stop(id) } else { library.play(id) }
    }

    func applicationWillTerminate(_ notification: Notification) { library?.flushEdits() }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let openFiles { openFiles(urls) } else { pending += urls }
    }

    func flush() {
        guard let openFiles, !pending.isEmpty else { return }
        openFiles(pending)
        pending = []
    }
}

@main
struct NotWindowsApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var engines: EngineManager
    @State private var runtime: RuntimeManager
    @State private var library: GameLibrary
    @State private var navigation = AppNavigation()

    init() {
        let engines = EngineManager()
        let runtime = RuntimeManager()
        _engines = State(initialValue: engines)
        _runtime = State(initialValue: runtime)
        _library = State(initialValue: GameLibrary(engines: engines, runtime: runtime))
    }

    var body: some Scene {
        Window("notwindows", id: "library") {
            ContentView()
                .environment(library)
                .environment(engines)
                .environment(runtime)
                .environment(navigation)
                .frame(minWidth: 860, minHeight: 560)
                .onAppear {
                    appDelegate.openFiles = { urls in navigation.open(urls, into: library) }
                    appDelegate.library = library
                    appDelegate.flush()
                    #if DEBUG || DEBUG_HOOKS
                    DebugSnapshots.install(library: library, navigation: navigation)
                    #endif
                }
        }
        .defaultSize(width: 1180, height: 760)
        .commands { NotWindowsCommands(library: library, navigation: navigation) }

        Settings {
            SettingsView()
                .environment(library)
                .environment(engines)
                .environment(runtime)
        }
    }
}

struct NotWindowsCommands: Commands {
    let library: GameLibrary
    let navigation: AppNavigation

    private var selectedID: UUID? { navigation.selection?.gameID }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Game…") { navigation.addGameMode = .existing }
                .keyboardShortcut("n")
            Button("Install Game…") { navigation.addGameMode = .installer }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Divider()
            Button("Import Sikarugir Wrapper…") { navigation.importWrapper(into: library) }
                .keyboardShortcut("i", modifiers: [.command, .shift])
        }

        CommandMenu("Game") {
            Button("Play") { if let id = selectedID { library.play(id) } }
                .keyboardShortcut("r")
                .disabled(selectedID.map { library.state(of: $0).isBusy } ?? true)
            Button("Stop") { if let id = selectedID { library.stop(id) } }
                .keyboardShortcut(".")
                .disabled(selectedID.map { !library.state(of: $0).isBusy } ?? true)
            Divider()
            Button("Open C: Drive") {
                if let game = library.game(selectedID) { NSWorkspace.shared.open(game.driveC) }
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(selectedID == nil)
            Menu("Windows Tools") {
                ForEach(WineTool.allCases) { tool in
                    Button(tool.title) { if let id = selectedID { library.open(tool, for: id) } }
                }
            }
            .disabled(selectedID == nil)
            Divider()
            Button("Export Settings…") { if let game = library.game(selectedID) { SettingsTransfer.export(game, library: library) } }
                .disabled(selectedID == nil)
            Button("Import Settings…") { if let game = library.game(selectedID) { SettingsTransfer.chooseAndImport(into: game, library: library) } }
                .disabled(selectedID == nil)
            Divider()
            Button("Stop All Games") { library.stopAll() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(library.runningCount == 0)
        }
    }
}
