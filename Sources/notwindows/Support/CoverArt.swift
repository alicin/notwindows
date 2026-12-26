import AppKit

/// Finds a game's box art: in the Windows Steam client's own cache, or else from Steam's store.
enum CoverArt {
    /// The portrait cover Steam has downloaded for `appID`. Newer clients keep it in a folder named after its hash.
    static func steamCacheFile(appID: Int, prefix: URL) -> URL? {
        guard let root = SteamLibraryScanner.steamRoot(in: prefix) else { return nil }
        let cache = root.appendingPathComponent("appcache/librarycache", isDirectory: true)
        let folder = cache.appendingPathComponent(String(appID), isDirectory: true)
        let inside = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
        return ([folder, cache] + inside.filter(\.isDirectoryURL)).lazy
            .flatMap { [$0.appendingPathComponent("library_600x900.jpg"), $0.appendingPathComponent("\(appID)_library_600x900.jpg")] }
            .first { isImage($0) }
    }

    /// The double-size file: the plain one is 300 pixels wide, and a card needs up to 420 on a Retina display.
    static func storeURL(appID: Int) -> URL { URL(string: "https://shared.steamstatic.com/store_item_assets/steam/apps/\(appID)/library_600x900_2x.jpg")! }

    /// Where the store's answer about an app says its cover is.
    static func listedURL(inStoreItem data: Data) -> URL? {
        struct Answer: Decodable { let response: Items }
        struct Items: Decodable { let store_items: [Item] }
        struct Item: Decodable { let assets: Assets? }
        struct Assets: Decodable { let asset_url_format: String; let library_capsule, library_capsule_2x: String? }
        guard let assets = (try? JSONDecoder().decode(Answer.self, from: data))?.response.store_items.first?.assets,
              let file = assets.library_capsule_2x ?? assets.library_capsule, !file.isEmpty else { return nil }
        let base = URL(string: "https://shared.steamstatic.com/store_item_assets/")!
        guard let url = URL(string: assets.asset_url_format.replacingOccurrences(of: "${FILENAME}", with: file), relativeTo: base)?.absoluteURL,
              url.scheme == "https", url.host() == base.host() else { return nil }
        return url
    }

    private static func isImage(_ file: URL) -> Bool { (try? Data(contentsOf: file)).map(isImage) ?? false }

    static func isImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return false }
        return (properties[kCGImagePropertyPixelWidth] as? Int ?? 0) > 100
    }

    /// Scales large pictures down, since a cover is never drawn bigger than a card.
    static func prepared(_ data: Data, maxPixels: Int = 900) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
              ] as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}

extension Game {
    var coverURL: URL { directory.appendingPathComponent("cover.png") }
}

extension GameLibrary {
    /// Looks for covers for the games that have none, one game at a time.
    func findCovers(for ids: [UUID]? = nil) {
        let wanted = ids ?? shownGames.map(\.id)
        let previous = coverTask
        coverTask = Task {
            await previous?.value
            for id in wanted {
                guard !Task.isCancelled else { return }
                await findCover(id)
            }
        }
    }

    private func findCover(_ id: UUID) async {
        guard let game = game(id), game.coverChoice == .automatic, !game.isSteamLauncher, covers[id] == nil, !game.coverURL.exists else { return }
        var appID = game.steamAppID ?? confidentMatch(for: game)
        if appID == nil, downloadsCovers {
            let found = try? await CompatSources.shared.steamSearch(TitleMatcher.tokens(game.name).joined(separator: " "))
            appID = found?.map { ($0.id, TitleMatcher.score($0.name, game.name)) }.filter { $0.1 >= Self.coverConfidence }.max { $0.1 < $1.1 }?.0
        }
        guard let appID else { return }
        let prefixes = games.filter(\.isSteamLauncher).map(\.prefixURL)
        var data = await Task.detached(priority: .utility) {
            prefixes.lazy.compactMap { CoverArt.steamCacheFile(appID: appID, prefix: $0) }.first.flatMap { try? Data(contentsOf: $0) }
        }.value
        if data == nil, downloadsCovers { data = await CompatSources.shared.cover(steamAppID: appID) }
        // Meanwhile the player can have chosen one.
        guard let data, self.game(id)?.coverChoice == .automatic, covers[id] == nil else { return }
        await writeCover(data, for: id)
    }

    /// The wrong game's box is worse than none, so this asks for more than Smart Setup's suggestions do.
    private static var coverConfidence: Double { 0.95 }

    private func confidentMatch(for game: Game) -> Int? {
        guard let match = compatReports[game.id]?.match, TitleMatcher.score(match.title, game.name) >= Self.coverConfidence else { return nil }
        return match.steamAppID
    }

    private func writeCover(_ data: Data, for id: UUID) async {
        guard let game = game(id) else { return }
        let artwork = await Task.detached(priority: .userInitiated) { () -> Artwork? in
            guard let png = CoverArt.prepared(data) else { return nil }
            do {
                try FileManager.default.createDirectory(at: game.directory, withIntermediateDirectories: true)
                try png.write(to: game.coverURL, options: .atomic)
            } catch { return nil }
            return Artwork.load(for: game)
        }.value
        guard let artwork, self.game(id) != nil else { return }
        replaceArtwork(artwork, for: id)
    }

    /// Uses the player's own picture as the cover.
    func setCover(_ data: Data, for id: UUID) {
        guard CoverArt.isImage(data) else {
            alert = AppAlert(title: "That picture can't be used", message: "Choose an image that's at least 100 pixels wide.")
            return
        }
        update(id) { $0.coverChoice = .custom }
        Task { await writeCover(data, for: id) }
    }

    /// Goes back to Steam's cover, or with `.none` to the design made from the icon.
    func resetCover(_ choice: Game.CoverChoice, for id: UUID) {
        guard let game = game(id) else { return }
        update(id) { $0.coverChoice = choice }
        try? FileManager.default.removeItem(at: game.coverURL)
        covers[id] = nil
        Task {
            if let artwork = await Task.detached(priority: .userInitiated, operation: { Artwork.load(for: game) }).value, covers[id] == nil {
                replaceArtwork(artwork, for: id)
            }
            if choice == .automatic { findCovers(for: [id]) }
        }
    }
}
