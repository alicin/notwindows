import Foundation
import Testing
@testable import notwindows

struct FrameLogTests {
    /// A second at 50 fps.
    private static let second = [Double](repeating: 20, count: 50)

    /// A line as the HUD writes it about every second.
    private func hud(first frame: Int, times: [Double] = second, pid: Int = 96160) -> String {
        "2026-12-27 03:26:40.228 wine[\(pid):3145434] metal-HUD: \(frame),43.64,193.43," + times.map { "\($0),2.01" }.joined(separator: ",") + "\n"
    }

    private func count(_ text: String) -> FrameLog.Count? {
        var log = FrameLog(URL(fileURLWithPath: "/nowhere"))
        return log.count(in: text)
    }

    private func rate(_ text: String) -> Double? { count(text).map { $0.frames / $0.seconds } }

    @Test func readsTheHUD() throws {
        #expect(count(hud(first: 65)) == nil, "how many frames a line covers only shows in the next")
        #expect(count(hud(first: 65) + hud(first: 115) + hud(first: 165)) == .init(frames: 100, seconds: 2, process: 96160, times: Self.second + Self.second))
        // At high rates a line lists only the frames that made it to the screen.
        #expect(try #require(rate(hud(first: 100, times: Array(repeating: 10, count: 25)) + hud(first: 220))) == 480)
        #expect(count(hud(first: 65, times: [500, 9000]) + hud(first: 67)) == .init(frames: 2, seconds: 9.5, process: 96160, times: [500, 9000]))
        // Another program's output can be on the same line.
        #expect(try #require(rate(hud(first: 65) + "loading le" + hud(first: 115))) == 50)
        // A new window starts counting from the beginning.
        #expect(count(hud(first: 900) + hud(first: 1, times: [30, 30]) + hud(first: 3)) == .init(frames: 2, seconds: 0.06, process: 96160, times: [30, 30]))
    }

    @Test func readsWinesOwnLines() throws {
        func line(_ rate: String, _ chain: String = "0x7f979d8a1f60") -> String { "01d4:trace:fps:win32u_vkQueuePresentKHR \(chain) @ approx \(rate)fps, total 64.45fps\n" }
        #expect(count(line("0.00")) == nil, "Wine's first line comes before anything was counted")
        #expect(try #require(rate(line("0.00") + line("58.00") + line("62.00"))) == 60)
        #expect(try #require(rate("01bc:trace:fps:wined3d_cs_exec_present 00000000007F2790 @ approx 61.50fps\n")) == 61.5)
        // A launcher's window next to the game's.
        #expect(try #require(rate(line("10.00", "0x1") + line("60.00", "0x2") + line("60.00", "0x2"))) == 60)
        // The HUD has what goes through Vulkan as well, but not what WineD3D draws.
        #expect(try #require(count(line("70.00") + hud(first: 65) + hud(first: 115) + line("70.00") + line("70.00"))).times.isEmpty, "it came before the HUD's first")
        var log = FrameLog(URL(fileURLWithPath: "/nowhere"))
        _ = log.count(in: hud(first: 65))
        #expect(log.count(in: line("70.00") + hud(first: 115) + line("70.00"))?.times == Self.second)
        #expect(log.count(in: hud(first: 165) + "01bc:trace:fps:wined3d_cs_exec_present 01 @ approx 61.50fps\n")?.times == [])
    }

    @Test func followsAGrowingLog() throws {
        let file = try makeFile("log", in: temporaryFolder(), contents: Data(("header\n" + hud(first: 65)).utf8))
        var log = FrameLog(file), late = FrameLog(file, fromEnd: true)
        #expect(log.next() == nil && late.next() == nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        let line = Data(hud(first: 115, times: [20, 20]).utf8)
        let counted = FrameLog.Count(frames: 50, seconds: 1, process: 96160, times: Self.second)
        try handle.write(contentsOf: line.prefix(60))
        #expect(log.next() == nil, "half a line isn't read")
        try handle.write(contentsOf: line.dropFirst(60))
        #expect(log.next() == counted)
        #expect(log.next() == nil)
        // One that joined later hasn't seen the line this one completes.
        #expect(late.next() == nil)
        try handle.write(contentsOf: Data(hud(first: 117).utf8))
        #expect(late.next() == .init(frames: 2, seconds: 0.04, process: 96160, times: [20, 20]))
    }

    @Test func keepsTheLogReadable() throws {
        let measured = (0..<400).map { hud(first: $0) + "01d4:trace:fps:x 0x1 @ approx 60.00fps\n" }.joined()
        let text = "WINEDEBUG=-all,trace+fps\nMTL_HUD_LOG_ENABLED=1\n" + measured + "0530:err:module:import_dll Library SDL2.dll not found\n" + measured + "last"
        let clean = "WINEDEBUG=-all,trace+fps\nMTL_HUD_LOG_ENABLED=1\n0530:err:module:import_dll Library SDL2.dll not found\nlast"
        let file = try makeFile("log", in: temporaryFolder(), contents: Data(text.utf8))
        #expect(LogDiagnostics.readTail(file, limit: 1 << 20) == clean)
        // The lines that matter are further back than the limit reaches.
        #expect(LogDiagnostics.readTail(file, limit: 20_000) == clean)
        FrameLog.clean(file)
        #expect(try String(contentsOf: file, encoding: .utf8) == clean)
        // An ordinary log is cut at the limit, at the start of a line.
        try Data((0..<100).map { "line \($0)\n" }.joined().utf8).write(to: file)
        #expect(LogDiagnostics.readTail(file, limit: 20) == "line 98\nline 99\n")
    }
}

struct FrameTimesTests {
    private let play = [Double](repeating: 20, count: 500)

    private func slowestRate(_ times: [Double]) -> Double? {
        var all = FrameTimes()
        _ = all.add(times)
        return all.slowestRate.map { ($0 * 10).rounded() / 10 }
    }

    /// How many of the frames count as play.
    private func played(_ times: [Double]) -> Int {
        var all = FrameTimes()
        return all.add(times).count
    }

    @Test func averagesTheSlowestHundredth() throws {
        let quick = [Double](repeating: 10, count: 990)
        #expect(try #require(slowestRate(quick + [Double](repeating: 50, count: 10))).rounded() == 20)
        #expect(try #require(slowestRate(quick + [Double](repeating: 50, count: 5) + quick.prefix(5))).rounded() == 33)
        // A display that keeps the pace.
        for rate in [30.0, 60, 120] { #expect(try #require(slowestRate(Array(repeating: 1000 / rate, count: 1000))).rounded() == rate) }
        #expect(slowestRate(Array(quick.prefix(299))) == nil, "a few seconds say little")
        #expect(slowestRate([Double](repeating: 0, count: 1000)) != nil)
    }

    @Test func tellsLoadingScreensFromStutter() {
        #expect(played(play + [400] + play) == 1001, "one slow frame is stutter")
        #expect(played(play + [400, 950, 700, 90, 300] + play) == 1000, "several are a loading screen, with what's in between")
        #expect(played(play + [9000] + play) == 1000, "and so is a picture that stands still")
        #expect(played(play + [400, 9000] + play) == 1000)
        // Freezes that keep coming back.
        #expect(played((0..<20).flatMap { _ in [250] + [Double](repeating: 20, count: 30) } + play) == 20 * 31 + 500)
        // The figure only shows the last of these.
        #expect(slowestRate(play + [400, 950, 700] + play) == slowestRate(play))
        #expect(slowestRate(play + [400] + play) != slowestRate(play))
    }

    @Test func takesItsTimeToTell() {
        var times = FrameTimes()
        let quick = Array(play.prefix(20))
        #expect(times.add([20, 400]) == [20], "it can still go either way")
        #expect(times.add(quick) == [])
        #expect(times.add([20]) == [400] + quick + [20])
        #expect(times.add([400] + quick) == [] && times.add([500]) == [] && times.add(play) == play)
    }

    @Test func countsGamesThatAreThisSlow() throws {
        var all = FrameTimes()
        let slow = [Double](repeating: 250, count: 480)
        #expect(all.add(slow) == [], "two minutes can be a loading screen")
        #expect(all.add([250]).count == 481)
        #expect(try #require(all.slowestRate).rounded() == 4)
        // Its state survives notwindows quitting.
        #expect(try JSONDecoder().decode(FrameTimes.self, from: JSONEncoder().encode(all)) == all)
    }
}

struct PerformanceRecordTests {
    /// What the HUD reports for frames that take this long, all of which are shown.
    private func sample(_ times: [Double], process: Int32 = 1, renderer: String? = nil) -> PerformanceSample {
        let seconds = times.reduce(0, +) / 1000
        return PerformanceSample(seconds: seconds, frames: .init(frames: Double(times.count), seconds: seconds, process: process, times: times), renderer: renderer)
    }

    @Test func leavesLoadingScreensOut() throws {
        var record = PerformanceRecord(start: Date(), renderer: "DXMT")
        for _ in 0..<10 { record.add(sample([Double](repeating: 500, count: 4))) }
        #expect(record.frameRate.seconds == 0 && record.slowestRate == nil && record.seconds == 20)
        for _ in 0..<10 { record.add(sample([Double](repeating: 20, count: 100))) }
        #expect(abs(record.frameRate.average - 50) < 0.001 && record.frameRate.seconds == 20)
        #expect(try #require(record.slowestRate).rounded() == 50)
        // One slow frame counts, once it's clear that it's alone.
        record.add(sample([400]))
        #expect(record.frameRate.seconds == 20)
        record.add(sample([Double](repeating: 20, count: 100)))
        #expect(abs(record.frameRate.seconds - 22.4) < 0.001 && abs(record.frameRate.average - 1101 / 22.4) < 0.001)
        #expect(try #require(record.slowestRate).rounded() == 18)
    }

    @Test func keepsTheLauncherApart() throws {
        let launcher = sample([Double](repeating: 100, count: 20), process: 1, renderer: "D9VK")
        let game = sample([Double](repeating: 10, count: 200), process: 2, renderer: "DXMT")
        var record = PerformanceRecord(start: Date(), renderer: "DXVK")
        for _ in 0..<20 { record.add(launcher) }
        #expect(record.renderer == "D9VK" && record.frameRate.average == 10)
        // The game takes over once it has drawn more, and stays when the launcher comes back at the end.
        for _ in 0..<10 { record.add(game) }
        for _ in 0..<20 { record.add(launcher) }
        #expect(record.renderer == "DXMT" && record.frameRate.average == 100 && record.frameRate.seconds == 20)
        #expect(try #require(record.slowestRate).rounded() == 100)
        #expect(try JSONDecoder().decode(PerformanceRecord.self, from: JSONEncoder().encode(record)) == record)
        // What WineD3D draws comes without a process, and without times.
        record = PerformanceRecord(start: Date(), renderer: "WineD3D")
        for _ in 0..<20 { record.add(launcher) }
        #expect(record.renderer == "D9VK")
        for _ in 0..<40 { record.add(PerformanceSample(seconds: 2, frames: .init(frames: 90, seconds: 2))) }
        #expect(record.renderer == "WineD3D" && record.frameRate.average == 45 && record.slowestRate == nil)
    }

    @Test func keepsAResultForEachRenderer() throws {
        func session(_ renderer: String, _ rate: Double, minutes: Double, day: Double) -> PerformanceRecord {
            var record = PerformanceRecord(start: Date(timeIntervalSince1970: 1_766_000_000 + day * 86_400), renderer: renderer, frameLimit: 60)
            record.add(PerformanceSample(seconds: minutes * 60, frames: .init(frames: rate * minutes * 60, seconds: minutes * 60, times: [20])))
            return record
        }
        var game = Game(name: "Compared")
        game.keep(session("DXMT", 50, minutes: 30, day: 0))
        game.keep(session("D3DMetal", 58, minutes: 2, day: 1))
        #expect(game.rendererResults.map(\.renderer) == ["DXMT", "D3DMetal"] && game.lastPerformance?.renderer == "D3DMetal")
        game.keep(session("DXMT", 55, minutes: 5, day: 2))
        #expect(game.rendererResults.map(\.frameRate.average) == [58, 55], "the latest counts")
        game.keep(session("DXMT", 12, minutes: 0.5, day: 3))
        #expect(game.rendererResults.map(\.frameRate.average) == [58, 55] && game.lastPerformance?.frameRate.average == 12, "a quick look says too little")
        #expect(game.lastPerformance?.drawings == nil && game.rendererResults.allSatisfy { $0.drawings == nil && $0.frameLimit == 60 })
        #expect(try JSONDecoder().decode(Game.self, from: JSONEncoder().encode(game)) == game)
    }

    @Test func averagesOverTime() {
        var figure = PerformanceRecord.Figure()
        figure.add(60, for: 3)
        figure.add(20, for: 1)
        figure.add(500, for: 0)
        #expect(figure.average == 50 && figure.highest == 60 && figure.seconds == 4)
    }

    @Test func keepsTheLatestFrameRateForAWhile() {
        var live = LivePerformance(record: PerformanceRecord(start: Date(), renderer: "DXMT"), logsFrames: true)
        live.add(PerformanceSample(seconds: 2, frames: .init(frames: 120, seconds: 2), processor: 0.25, memory: 100))
        live.add(PerformanceSample(seconds: 2, processor: 0.75, memory: 300))
        #expect(live.frameRate == 60 && live.processor == 0.75 && live.record.processor.average == 0.5 && live.record.memory.highest == 300)
        live.add(PerformanceSample(seconds: 9))
        #expect(live.frameRate == nil && live.record.frameRate.average == 60)
    }

    /// macOS counts processor time in ticks, whose length differs between Macs.
    @Test func measuresProcessorTimeInSeconds() throws {
        let before = try #require(PerformanceMonitor.usage(of: getpid()))
        let start = clock()
        var x = 1.0
        while clock() - start < CLOCKS_PER_SEC / 4 { x = (x * 1.000001).truncatingRemainder(dividingBy: 7) }
        let after = try #require(PerformanceMonitor.usage(of: getpid()))
        let used = Double(clock() - start) / Double(CLOCKS_PER_SEC)
        // Other tests can be using the processor in between.
        #expect(after.time - before.time > 0.2 && after.time - before.time < used + 2 && x > 0)
        #expect(after.start == before.start && after.memory > 1_000_000)
        #expect(PerformanceMonitor.usage(of: -1) == nil)
    }

    @Test func namesTheRendererInUse() {
        func renderer(_ files: String...) -> String? {
            PerformanceMonitor.renderer(loadedAs: Set(files.map { file in
                let parts = file.split(separator: "/", maxSplits: 1)
                return parts[0] == "wine" ? "/x/Engines/E/wswine.bundle/lib/wine/x86_64-windows/\(parts[1])" : "/x/Frameworks/renderer/\(parts[0])/wine/x86_64-windows/\(parts[1])"
            }).union(files.contains("wine/winevulkan.dll") ? ["/x/Engines/E/wswine.bundle/lib/wine/x86_64-unix/winevulkan.so"] : []))
        }
        // An emulator that links Direct3D 9 and draws with 11.
        #expect(renderer("d9vk/d3d9.dll", "dxmt/d3d11.dll", "dxmt/dxgi.dll", "wine/opengl32.dll") == "DXMT")
        #expect(renderer("d9vk/d3d9.dll", "d3dmetal/d3d11.dll", "d3dmetal/dxgi.dll") == "D3DMetal")
        #expect(renderer("dxvk/d3d9.dll", "d3dmetal/d3d11.dll", "d3dmetal/d3d12.dll", "d3dmetal/d3d12core.dll") == "D3DMetal")
        #expect(renderer("d9vk/d3d9.dll", "wine/winevulkan.dll", "wine/wined3d.dll") == "D9VK")
        #expect(renderer("dxvk3/d3d11.dll", "dxvk3/dxgi.dll", "wine/winevulkan.dll") == "DXVK")
        // D3DMetal has no 32-bit files, so Wine's own take over.
        #expect(renderer("wine/d3d11.dll", "wine/wined3d.dll", "wine/winevulkan.dll") == "WineD3D")
        // It could be either, or neither.
        #expect(renderer("d9vk/d3d9.dll", "dxmt/d3d11.dll", "wine/winevulkan.dll") == nil)
        #expect(renderer("d9vk/d3d9.dll", "wine/opengl32.dll") == nil)
        #expect(renderer() == nil)
        var record = PerformanceRecord(start: Date(), renderer: "D9VK")
        record.add(PerformanceSample(seconds: 2))
        #expect(record.renderer == "D9VK", "until it's known")
        record.add(sample([20], renderer: "D3DMetal"))
        #expect(record.renderer == "D3DMetal")
    }

    @Test func readsTemperaturesWhereThereAreAny() async {
        let reading = await Thermometer.shared.read()
        for value in [reading.processor, reading.graphics].compactMap({ $0 }) { #expect((10...130).contains(value)) }
        let m5 = Thermometer.sort(["TB0T", "Te04", "Tg0C", "Tg1A", "Tp00", "Tp12", "Tf04"])
        #expect(m5.processor == ["Te04", "Tp00", "Tp12"] && m5.graphics == ["Tg0C", "Tg1A"])
        let m3 = Thermometer.sort(["TB0T", "Te05", "Tf04", "Tf14", "Tf2A", "Tf4E"])
        #expect(m3.processor == ["Te05", "Tf04", "Tf4E"] && m3.graphics == ["Tf14", "Tf2A"])
    }

    @Test func asksForTheFrameRateOnlyWhenMeasuring() {
        func environment(measures: Bool, _ change: (inout GameSettings) -> Void = { _ in }) -> [String: String] {
            var settings = GameSettings()
            change(&settings)
            return WineEnvironment.make(engine: Engine(name: "WS12WineSikarugir11.0_1", directory: URL(fileURLWithPath: "/engine")), runtime: Runtime(name: "Template-1", directory: URL(fileURLWithPath: "/runtime")),
                                        prefix: URL(fileURLWithPath: "/prefix"), settings: settings, measuresFrames: measures, base: [:])
        }
        let off = environment(measures: false)
        #expect(off["MTL_HUD_ENABLED"] == "0" && off["MTL_HUD_LOG_ENABLED"] == nil && off["WINEDEBUG"]?.contains("fps") == false)
        let on = environment(measures: true)
        #expect(on["MTL_HUD_ENABLED"] == "1" && on["MTL_HUD_LOG_ENABLED"] == "1" && on["MTL_HUD_HIDDEN"] == "1" && on["WINEDEBUG"]?.hasSuffix(",trace+fps") == true)
        // A player who wants to see the HUD still does, and their own variables win.
        #expect(environment(measures: true) { $0.metalHUD = true }["MTL_HUD_HIDDEN"] == nil)
        #expect(environment(measures: true) { $0.environment = [EnvironmentVariable(key: "WINEDEBUG", value: "+seh")] }["WINEDEBUG"] == "+seh")
    }
}

extension LibraryTests {
    @Suite(.serialized)
    @MainActor
    struct MeasuringTests {
        let fake: FakeWine
        var library: GameLibrary { fake.library }

        init() throws {
            fake = try FakeWine()
            library.measuringInterval = 0.1
            library.isDisplayAsleep = { false }
            library.isInFront = { _ in false }
        }

        private func append(_ text: String, to log: URL) throws {
            let handle = try FileHandle(forWritingTo: log)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }

        @Test func followsAGameAndKeepsItsLastSession() async throws {
            let game = try fake.addGame("Measured")
            library.setMeasured(true, for: game.id)
            library.play(game.id)
            #expect(await fake.wait { library.performance[game.id] != nil })
            #expect(library.heartbeats[game.id]?.logsFrames == true)
            #expect(try String(contentsOf: game.lastLogURL, encoding: .utf8).contains("MTL_HUD_LOG_ENABLED=1"))
            try append("01d4:trace:fps:wined3d_cs_exec_present 01 @ approx 45.00fps\nerr:something\n", to: game.lastLogURL)
            #expect(await fake.wait { library.performance[game.id]?.frameRate == 45 })
            #expect(await fake.wait { library.heartbeats[game.id]?.performance?.frameRate.average == 45 })
            library.stop(game.id)
            #expect(await fake.wait { library.state(of: game.id) == .idle })
            #expect(library.performance.isEmpty && library.measuring.isEmpty)
            #expect(library.game(game.id)?.lastPerformance == nil, "a moment isn't worth keeping")
            #expect(await fake.wait { (try? String(contentsOf: game.lastLogURL, encoding: .utf8))?.contains("trace:fps") == false })
            #expect(try String(contentsOf: game.lastLogURL, encoding: .utf8).contains("err:something"))
        }

        @Test func leavesClosingDownOut() async throws {
            let game = try fake.addGame("Closing")
            try makeFile("stubborn", in: game.prefixURL)
            library.measuringInterval = 0.02
            library.setMeasured(true, for: game.id)
            library.play(game.id)
            #expect(await fake.wait { library.performance[game.id] != nil })
            try append("01d4:trace:fps:wined3d_cs_exec_present 01 @ approx 45.00fps\n", to: game.lastLogURL)
            #expect(await fake.wait { library.heartbeats[game.id]?.performance?.frameRate.average == 45 })
            library.stop(game.id)
            try append("01d4:trace:fps:wined3d_cs_exec_present 01 @ approx 500.00fps\n", to: game.lastLogURL)
            var rates: Set<Double> = []
            #expect(await fake.wait {
                if let rate = library.heartbeats[game.id]?.performance?.frameRate.average { rates.insert(rate) }
                return library.state(of: game.id) == .idle
            })
            #expect(rates == [45])
        }

        @Test func onlyCountsTimeSpentInTheGame() async throws {
            let game = try fake.addGame("Behind")
            library.setMeasured(true, for: game.id)
            library.play(game.id)
            #expect(await fake.wait { library.performance[game.id] != nil })
            /// What it shows for a rate, and what the session's average is then.
            func draw(_ rate: Int) async throws -> Double? {
                try append("01d4:trace:fps:wined3d_cs_exec_present 01 @ approx \(rate).00fps\n", to: game.lastLogURL)
                #expect(await fake.wait { library.performance[game.id]?.frameRate == Double(rate) })
                return library.performance[game.id]?.record.frameRate.average
            }
            #expect(try await draw(40) == 40, "it may never be seen in front, such as in a virtual desktop")
            library.isInFront = { $0.id == game.id }
            #expect(try await draw(60) == 50)
            library.isInFront = { _ in false }
            #expect(try await draw(5) == 50, "shown, but not counted")
            #expect(library.performance[game.id]?.isCounting == false)
            library.isInFront = { _ in true }
            library.isDisplayAsleep = { true }
            #expect(try await draw(7000) == 50)
            let seconds = library.performance[game.id]?.record.seconds
            library.isDisplayAsleep = { false }
            #expect(await fake.wait { library.performance[game.id]?.record.seconds != seconds }, "and it goes on afterwards")
            #expect(try await draw(80) == 60)
            library.stop(game.id)
            #expect(await fake.wait { library.state(of: game.id) == .idle })
        }

        @Test func canBeTurnedOnAndOffWhilePlaying() async throws {
            let game = try fake.addGame("Late")
            library.play(game.id)
            #expect(await fake.wait { library.state(of: game.id).isRunning })
            #expect(library.performance.isEmpty)
            library.setMeasured(true, for: game.id)
            #expect(library.performance[game.id]?.logsFrames == false, "the frame rate has to wait for the next launch")
            #expect(await fake.wait { (library.performance[game.id]?.record.seconds ?? 0) > 0.2 })
            library.setMeasured(false, for: game.id)
            #expect(library.performance.isEmpty && library.heartbeats[game.id]?.performance == nil)
            library.stop(game.id)
            #expect(await fake.wait { library.state(of: game.id) == .idle })
        }

        @Test func survivesNotwindowsQuitting() async throws {
            let game = try fake.addGame("Away")
            library.setMeasured(true, for: game.id)
            var record = PerformanceRecord(start: Date(timeIntervalSince1970: 1_766_000_000), renderer: "DXMT")
            record.add(PerformanceSample(seconds: 600, frames: .init(frames: 36_000, seconds: 600), processor: 0.3, memory: 5e9))
            var heartbeat = SessionHeartbeat.starting(at: Date().addingTimeInterval(-600), setup: nil, logsFrames: true)
            heartbeat.performance = record
            try JSONEncoder().encode(heartbeat).write(to: game.heartbeatURL)
            await library.resumeSessions()
            let kept = try #require(library.game(game.id)?.lastPerformance)
            #expect(kept.frameRate.average == 60 && kept.renderer == "DXMT" && kept.memory.highest == 5e9)
            // It's still there after reopening notwindows, and isn't part of the settings that are shared or reset.
            library.flushEdits()
            library.load()
            #expect(library.game(game.id)?.lastPerformance == kept && library.game(game.id)?.isMeasured == true)
            #expect(library.game(game.id)?.rendererResults == [kept])
            library.clearMeasurements(game.id)
            #expect(library.game(game.id)?.lastPerformance == nil && library.game(game.id)?.rendererResults == [] && library.game(game.id)?.isMeasured == true)
        }

        @Test func leavesTheSteamClientOut() throws {
            let (steam, game) = try fake.addSteam()
            for id in [steam.id, game.id] { library.setMeasured(true, for: id) }
            #expect(library.session(for: steam.id)?.logsFrames == false && library.session(for: game.id)?.logsFrames == true)
        }
    }
}
