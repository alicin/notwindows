import Foundation

/// How long the frames of a session stayed on screen, in milliseconds, without its loading screens.
struct FrameTimes: Codable, Hashable {
    /// How many frames there were of each length, in steps of 1%.
    private var counts: [Int: Int] = [:]
    /// From one slow frame to the latest, while they can still turn out to be a loading screen, and the frames since.
    private var held: [Double] = []
    private var since: [Double] = []

    /// Adds frames in the order they were shown. Returns those that turned out to be play, some from earlier calls.
    ///
    /// One slow frame is stutter. Several in quick succession are a loading screen, and so is a picture that stands still
    /// for over a second. When it goes on for minutes, that's just how slow the game is.
    mutating func add(_ times: [Double]) -> [Double] {
        var played: [Double] = []
        for time in times {
            if time > 200 {
                held += since + [time]
                since = []
                let moving = held.filter { $0 <= 1000 }
                if moving.reduce(0, +) > 120_000 {
                    played += moving
                    held = []
                }
            } else if held.isEmpty {
                played.append(time)
            } else {
                since.append(time)
                if since.reduce(0, +) > min(held.reduce(0, +), 1000) {
                    played += (held.count == 1 && held[0] <= 1000 ? held : []) + since
                    held = []
                    since = []
                }
            }
        }
        for time in played { counts[Int((log(max(time, 0.01)) * 100).rounded()), default: 0] += 1 }
        return played
    }

    /// The frame rate during the slowest 1% of the frames, which is where stutter shows. Nil until there are enough.
    var slowestRate: Double? {
        let total = counts.values.reduce(0, +)
        guard total >= 300 else { return nil }
        var left = total / 100, time = 0.0
        for (step, count) in counts.sorted(by: { $0.key > $1.key }) where left > 0 {
            time += exp(Double(step) / 100) * Double(min(count, left))
            left -= min(count, left)
        }
        return Double(total / 100) * 1000 / time
    }
}
