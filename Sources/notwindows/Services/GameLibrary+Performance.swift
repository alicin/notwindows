import Foundation

extension PerformanceRecord {
    /// A few seconds say more about starting up than about the game.
    var isWorthKeeping: Bool { seconds >= 15 }
    /// Whether it says enough to compare one renderer with another.
    var isComparable: Bool { frameRate.seconds >= 60 }
}

extension Game {
    /// Keeps what a session used, and as the renderer's result if it was long enough for that.
    mutating func keep(_ record: PerformanceRecord) {
        var record = record
        record.drawings = nil
        lastPerformance = record
        guard record.isComparable else { return }
        rendererResults.removeAll { $0.renderer == record.renderer }
        rendererResults.append(record)
    }
}

extension GameLibrary {
    /// Turns measuring on or off. A game that is running can be followed at once, though its frame rate only gets into
    /// the log from the next launch.
    func setMeasured(_ isMeasured: Bool, for id: UUID) {
        update(id) { $0.isMeasured = isMeasured }
        if !isMeasured {
            stopMeasuring(id)
            heartbeats[id]?.performance = nil
        } else if let run = activities[id], state(of: id).isRunning {
            startMeasuring(run)
        }
    }

    /// Follows a running game that is to be measured until it ends.
    func startMeasuring(_ run: Activity) {
        let id = run.gameID
        guard let game = game(id), game.isMeasured, !game.isSteamLauncher, let heartbeat = heartbeats[id] else { return }
        let logsFrames = heartbeat.logsFrames == true
        // Frames from before measuring began, or that were already counted, stay out.
        let isUnderway = heartbeat.performance != nil || Date().timeIntervalSince(heartbeat.start) > 5
        let engine = engines.engine(named: launcher(of: game)?.engineName ?? game.engineName)
        // What it was launched with, if it's known. The settings can have changed since.
        let launched = heartbeat.setup?.settings ?? game.settings
        let settings = engine.map { WineEnvironment.renderers(for: launched, engine: $0) } ?? launched
        let monitor = PerformanceMonitor(prefix: game.prefixURL, target: sharesServer(game) ? processTarget(for: game) : nil,
                                         log: logsFrames ? FrameLog(game.lastLogURL, fromEnd: isUnderway) : nil)
        let new = PerformanceRecord(start: Date(), renderer: settings.renderer(for: nil),
                                    frameLimit: settings.frameLimit > 0 ? settings.frameLimit : nil, isRetina: settings.retinaMode)
        performance[id] = LivePerformance(record: heartbeat.performance ?? new, logsFrames: logsFrames)
        measuring[id]?.cancel()
        measuring[id] = Task { [weak self] in
            // Otherwise macOS slows notwindows down while it's behind a full-screen game.
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Measuring \(game.name)")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            if heartbeat.performance == nil, let executable = game.executableURL {
                let api = await Task.detached(priority: .utility) { ExecutableAnalyzer.analyze(executable).graphicsAPI }.value
                guard !Task.isCancelled else { return }
                self?.performance[id]?.record.renderer = settings.renderer(for: api)
            }
            var wasInFront = false, wasAway = false
            while true {
                try? await Task.sleep(for: .seconds(self?.measuringInterval ?? 0))
                let sample = await monitor.sample()
                // Closing down doesn't count. Some games race through thousands of empty frames while they do.
                guard let self, !Task.isCancelled, !self.stopRequests.contains(id) else { return }
                // Nor does time spent elsewhere. Games slow down behind other windows, or race when no display sets the pace.
                let isInFront = self.isInFront(game)
                wasInFront = wasInFront || isInFront
                let isAway = self.isDisplayAsleep() || wasInFront && !isInFront
                self.performance[id]?.add(sample, counts: !isAway && !wasAway)
                self.heartbeats[id]?.performance = self.performance[id]?.record
                wasAway = isAway
            }
        }
    }

    func clearMeasurements(_ id: UUID) {
        update(id) {
            $0.lastPerformance = nil
            $0.rendererResults = []
        }
    }

    func stopMeasuring(_ id: UUID) {
        measuring.removeValue(forKey: id)?.cancel()
        performance[id] = nil
    }
}
