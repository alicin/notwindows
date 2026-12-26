import AppKit

/// When a display can show a new frame. DXMT and D3DMetal hand frames to macOS with the least time each should stay up,
/// and one that's due between two refreshes waits for the next. So on a 60 Hz display, a limit of 50 gives 30.
struct DisplayTiming: Equatable {
    /// Seconds between the moments the display can change, or 0 when it can at any moment.
    var granularity: TimeInterval
    /// The least time a frame stays up, in seconds.
    var shortestFrame: TimeInterval

    /// That of the main display, where games open.
    static var main: DisplayTiming {
        guard let screen = NSScreen.screens.first else { return DisplayTiming(granularity: 0, shortestFrame: 0) }
        return DisplayTiming(granularity: screen.displayUpdateGranularity, shortestFrame: screen.minimumRefreshInterval)
    }

    /// What a game limited to `limit` gets: that, or the closest rate below it that fits the display.
    func shownRate(for limit: Int) -> Int {
        guard limit > 0, granularity > 0 else { return limit }
        // A display's 60 Hz can really be 59.94, so a hundredth of a refresh doesn't count.
        return rate(refreshes: max((1 / (Double(limit) * granularity) - 0.01).rounded(.up), fewestRefreshes))
    }

    /// The rates from 30 up that fit, slowest first. Nil when any does.
    var fittingRates: [Int]? {
        guard granularity > 0 else { return nil }
        let slowest = max((1 / (30 * granularity) + 0.01).rounded(.down), fewestRefreshes)
        return stride(from: slowest, through: fewestRefreshes, by: -1).map(rate)
    }

    var refreshRate: Int { shortestFrame > 0 ? Int((1 / shortestFrame).rounded()) : 0 }

    private var fewestRefreshes: Double { max((shortestFrame / granularity).rounded(), 1) }

    /// Rounded up, since a frame that's due just after a refresh would wait for another.
    private func rate(refreshes: Double) -> Int { Int((1 / (refreshes * granularity) - 0.01).rounded(.up)) }
}
