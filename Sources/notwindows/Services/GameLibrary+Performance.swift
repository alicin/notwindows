import Foundation

extension PerformanceRecord {
    /// A few seconds say more about starting up than about the game.
    var isWorthKeeping: Bool { seconds >= 15 }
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
        performance[id] = LivePerformance(record: heartbeat.performance ?? PerformanceRecord(start: Date(), renderer: settings.renderer(for: nil)), logsFrames: logsFrames)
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
            while true {
                try? await Task.sleep(for: .seconds(self?.measuringInterval ?? 0))
                let sample = await monitor.sample()
                // Closing down doesn't count. Some games race through thousands of empty frames while they do.
                guard let self, !Task.isCancelled, !self.stopRequests.contains(id) else { return }
                self.performance[id]?.add(sample)
                self.heartbeats[id]?.performance = self.performance[id]?.record
            }
        }
    }

    func stopMeasuring(_ id: UUID) {
        measuring.removeValue(forKey: id)?.cancel()
        performance[id] = nil
    }
}
