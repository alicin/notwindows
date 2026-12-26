import AppKit
import SwiftUI

/// What the library draws for a game: its icon, and the colours and blurred backdrop made from it.
struct Artwork: @unchecked Sendable {
    var icon: NSImage
    var palette: IconPalette?
    var backdrop: NSImage?

    /// The game's artwork from disk. Colours and backdrop take a while to make, so they're kept next to the icon and
    /// made again only when it changes.
    static func load(for game: Game) -> Artwork? {
        guard let icon = NSImage(contentsOf: game.iconURL) else { return nil }
        let stamp = FileStamp(game.iconURL)
        if let data = try? Data(contentsOf: game.artworkCacheURL), let saved = try? PropertyListDecoder().decode(Saved.self, from: data),
           saved.version == Saved.currentVersion, saved.stamp == stamp {
            return Artwork(icon: icon, palette: saved.palette, backdrop: NSImage(data: saved.backdrop))
        }
        let artwork = make(from: icon)
        if let stamp, let saved = Saved(artwork, stamp: stamp), let data = try? PropertyListEncoder().encode(saved) {
            try? data.write(to: game.artworkCacheURL, options: .atomic)
        }
        return artwork
    }

    static func make(from icon: NSImage) -> Artwork {
        Artwork(icon: icon, palette: icon.palette(), backdrop: icon.backdrop())
    }

    private struct Saved: Codable {
        /// Raise when the way palettes or backdrops are made changes.
        static let currentVersion = 1

        var version = Saved.currentVersion
        var stamp: FileStamp
        /// Red, green and blue of the primary, secondary and glow colours.
        var colors: [[Double]]
        var backdrop: Data

        init?(_ artwork: Artwork, stamp: FileStamp) {
            guard let palette = artwork.palette, let backdrop = artwork.backdrop?.pngData() else { return nil }
            self.stamp = stamp
            self.backdrop = backdrop
            colors = [palette.primary, palette.secondary, palette.glow].map { color in
                guard let color = NSColor(color).usingColorSpace(.sRGB) else { return [0, 0, 0] }
                return [color.redComponent, color.greenComponent, color.blueComponent].map(Double.init)
            }
        }

        var palette: IconPalette? {
            let colors = colors.filter { $0.count == 3 }.map { Color(red: $0[0], green: $0[1], blue: $0[2]) }
            return colors.count == 3 ? IconPalette(primary: colors[0], secondary: colors[1], glow: colors[2]) : nil
        }
    }
}

extension Game {
    var artworkCacheURL: URL { directory.appendingPathComponent("artwork.plist") }
}
