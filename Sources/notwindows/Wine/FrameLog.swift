import Foundation

/// The frame rate, from the lines Apple's Metal HUD and Wine add to a game's log when asked to.
///
/// The HUD writes one about every second for each program that draws through Metal, starting with the number of the
/// first frame it covers and followed by the time on screen and on the GPU, in milliseconds, of each that was shown:
///
///     2026-12-27 03:26:40.228 wine[96160:3145434] metal-HUD: 185,43.64,193.43,16.67,2.01,16.67,1.03
///
/// Wine's `fps` channel does the same for what goes through Vulkan and WineD3D:
///
///     01d4:trace:fps:win32u_vkQueuePresentKHR 0x7f979d8a1f60 @ approx 63.79fps, total 64.45fps
struct FrameLog {
    struct Count: Equatable {
        var frames: Double
        var seconds: Double
        /// The Mac process that drew them, when the HUD says so.
        var process: Int32?
        /// How long each one that made it to the screen stayed there, in milliseconds and in order, when the HUD says so.
        var times: [Double] = []
    }

    private let url: URL
    private var offset: UInt64
    /// The start of a line that is still being written.
    private var rest = Data()
    /// Each program's last line from the HUD. How many frames it covers only shows in the next.
    private var last: [Substring: (frame: Double, times: [Double])] = [:]

    /// Starts at the end of the log for a game that has been running for a while.
    init(_ url: URL, fromEnd: Bool = false) {
        self.url = url
        offset = fromEnd ? (FileStamp(url)?.size).map(UInt64.init) ?? 0 : 0
    }

    /// The frames shown since the last call. Nil when the log says nothing new about them.
    mutating func next() -> Count? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        guard let new = try? handle.read(upToCount: 4 << 20), !new.isEmpty else { return nil }
        offset += UInt64(new.count)
        let data = rest + new
        guard let end = data.lastIndex(of: UInt8(ascii: "\n")) else {
            rest = data
            return nil
        }
        rest = Data(data[data.index(after: end)...])
        return count(in: String(decoding: data[...end], as: UTF8.self))
    }

    mutating func count(in text: String) -> Count? {
        var counts: [Substring: Count] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            if line.contains("metal-HUD: "), let m = line.firstMatch(of: #/\[(\d+):[^\]]*\] metal-HUD: (\d+),[\d.]+,[\d.]+,(.*)/#),
               let frame = Double(m.2) {
                let times = m.3.split(separator: ",").enumerated().filter { $0.offset.isMultiple(of: 2) }.compactMap { Double($0.element) }
                defer { last[m.1] = (frame, times) }
                guard let previous = last[m.1], frame > previous.frame, !previous.times.isEmpty else { continue }
                counts[m.1, default: Count(frames: 0, seconds: 0, process: Int32(m.1))].frames += frame - previous.frame
                // The times add up to what passed. The clock at the start of the line also runs while the Mac sleeps.
                counts[m.1]?.seconds += previous.times.reduce(0, +) / 1000
                counts[m.1]?.times += previous.times
            } else if line.contains(":trace:fps:"), let m = line.firstMatch(of: #/:trace:fps:(\w+) (\S+) @ approx ([\d.]+)fps/#),
                      let rate = Double(m.3), rate >= 1, last.isEmpty || !m.1.contains("vkQueuePresent") {
                // Covers at least the second and a half since the last. The first of all says 0. What goes through Vulkan
                // is in the HUD's lines as well, which say more.
                counts[m.2, default: Count(frames: 0, seconds: 0)].frames += rate * 1.5
                counts[m.2]?.seconds += 1.5
            }
        }
        // A launcher or a second window can be drawing too. The busiest is the game.
        return counts.values.max { $0.frames < $1.frames }
    }

    // MARK: Leaving the lines out

    private static let markers = ["metal-HUD: ", ":trace:fps:", "[libMTLHud]"].map { Data($0.utf8) }

    /// A log as it would be without measuring.
    static func removingLines(from log: Data) -> Data {
        guard markers.contains(where: { log.range(of: $0) != nil }) else { return log }
        var result = Data()
        var start = log.startIndex
        while start < log.endIndex {
            let end = log[start...].firstIndex(of: UInt8(ascii: "\n")).map { log.index(after: $0) } ?? log.endIndex
            // The marker follows a short prefix. The rest of a HUD line is long.
            let head = log[start..<min(end, start + 300)]
            if !markers.contains(where: { head.range(of: $0) != nil }) { result.append(log[start..<end]) }
            start = end
        }
        return result
    }

    /// Takes the lines out of the log of a game that has ended. They add a few megabytes for every hour.
    static func clean(_ url: URL) {
        guard let log = try? Data(contentsOf: url) else { return }
        let cleaned = removingLines(from: log)
        if cleaned.count < log.count { try? cleaned.write(to: url, options: .atomic) }
    }
}
