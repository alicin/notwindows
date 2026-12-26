import AppKit
import Foundation

/// A newer version of something notwindows uses, shown at the top of the library until it's installed or dismissed.
struct UpdateNotice: Identifiable, Hashable {
    enum Kind: Hashable {
        case runtime(String)
        case engine(current: Engine, latest: EngineCatalogItem)
        case app(version: String, page: URL)
    }

    let kind: Kind

    /// Also what's remembered when the notice is dismissed, so the version after it shows up again.
    var id: String {
        switch kind {
        case .runtime(let name): "runtime:\(name)"
        case .engine(_, let latest): "engine:\(latest.name)"
        case .app(let version, _): "app:\(version)"
        }
    }

    var title: String {
        switch kind {
        case .runtime(let name): "Runtime update: \(name)"
        case .engine(_, let latest): "\(latest.displayName) is available"
        case .app(let version, _): "notwindows \(version) is available"
        }
    }

    var detail: String {
        switch kind {
        case .runtime: "Newer DXVK, DXMT, MoltenVK and media libraries for every game."
        case .engine(let current, let latest): "You have \(current.displayName). It's a \(Format.bytes(latest.size)) download, and the one you have stays installed."
        case .app: "You have \(AppRelease.currentVersion ?? "an older version")."
        }
    }
}

/// The newest published version of notwindows itself.
struct AppRelease: Decodable, Equatable {
    let tag_name: String
    let html_url: URL

    var version: String { tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name }

    static var currentVersion: String? { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }

    static func latest() async -> AppRelease? {
        try? await Downloader.json(AppRelease.self, from: URL(string: "https://api.github.com/repos/alicin/notwindows/releases/latest")!)
    }

    func isNewer(than version: String?) -> Bool {
        guard let version else { return false }
        return self.version.compare(version, options: .numeric) == .orderedDescending
    }
}

extension GameLibrary {
    private static var dismissedKey: String { "dismissedUpdates" }
    private static var lastCheckKey: String { "lastUpdateCheck" }

    /// What's worth updating: the runtime, engines that games use, and notwindows.
    var updateNotices: [UpdateNotice] {
        var kinds: [UpdateNotice.Kind] = []
        if let release = appRelease, release.isNewer(than: AppRelease.currentVersion) { kinds.append(.app(version: release.version, page: release.html_url)) }
        if runtime.isUpdateAvailable, let name = runtime.latestName { kinds.append(.runtime(name)) }
        for engine in engines.installed where engine.name == engines.defaultEngineName || !games(using: engine).isEmpty {
            if let latest = engines.update(for: engine) { kinds.append(.engine(current: engine, latest: latest)) }
        }
        return kinds.map(UpdateNotice.init).filter { !dismissedUpdates.contains($0.id) }
    }

    func dismiss(_ notice: UpdateNotice) {
        dismissedUpdates.insert(notice.id)
        UserDefaults.standard.set(Array(dismissedUpdates), forKey: Self.dismissedKey)
    }

    /// Looks for updates once a day, and always while something needed to play is missing.
    func checkForUpdates() async {
        dismissedUpdates = Set(UserDefaults.standard.stringArray(forKey: Self.dismissedKey) ?? [])
        let isIncomplete = runtime.current == nil || engines.installed.isEmpty
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        guard isIncomplete || abs(last.timeIntervalSinceNow) > 86_400 else { return }
        async let catalog: Void = engines.refreshCatalog()
        async let latest: Void = runtime.checkForUpdate()
        async let release = AppRelease.latest()
        appRelease = await release
        _ = await (catalog, latest)
        // Offline counts as not having looked.
        if runtime.latestName != nil, engines.catalogError == nil { UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey) }
    }

    /// Installs a newer engine and offers to move the games of the one it follows to it.
    func install(_ latest: EngineCatalogItem, replacing old: Engine) async {
        do {
            try await engines.install(latest)
        } catch {
            report("Download failed", error)
            return
        }
        guard let new = engines.engine(named: latest.name) else { return }
        let count = games(using: old).count
        guard count > 0 || engines.defaultEngineName == old.name else { return }
        let alert = NSAlert()
        alert.messageText = "Use \(new.displayName) now?"
        alert.informativeText = (count == 0 ? "It becomes the default engine." : "The \(count == 1 ? "game that uses" : "\(count) games that use") \(old.displayName) switch\(count == 1 ? "es" : "") to it. Wine updates each prefix the next time its game starts, and going back to an older engine afterwards doesn't always work.")
            + " \(old.displayName) stays installed."
        alert.addButton(withTitle: "Switch")
        alert.addButton(withTitle: "Not Now")
        guard await Confirmation.outsideTask({ alert.runModal() }) == .alertFirstButtonReturn else { return }
        moveGames(from: old, to: new)
    }

    /// Returns false, having said why, when one of them is running: its Wine server only listens to its own engine.
    @discardableResult
    func moveGames(from old: Engine, to new: Engine) -> Bool {
        if let busy = games(using: old).first(where: { state(of: $0.id).isBusy }) {
            alert = AppAlert(title: "\(busy.name) is running", message: "Stop it first, then pick \(new.displayName) in the game's settings or as the default engine.")
            return false
        }
        for game in games where game.engineName == old.name { update(game.id) { $0.engineName = new.name } }
        if engines.defaultEngineName == old.name { engines.defaultEngineName = new.name }
        return true
    }

    /// Replacing the runtime pulls the libraries from under running games.
    func updateRuntime() async {
        if let busy = busyGames.first {
            alert = AppAlert(title: "\(busy.name) is running", message: "It uses the runtime. Stop it first, then update.")
            return
        }
        do { try await runtime.installLatest() } catch { report("Runtime install failed", error) }
    }
}
