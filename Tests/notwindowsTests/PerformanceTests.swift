import Foundation
import Testing
@testable import notwindows

struct FrameLogTests {
    /// A line as the HUD writes it once it has shown `frames` more frames.
    private func hud(_ time: String, first frame: Int, frames: Int = 60, interval: Double = 16.67, pid: Int = 96160) -> String {
        "2026-12-27 \(time) wine[\(pid):3145434] metal-HUD: \(frame),43.64,193.43," + (0..<frames).map { _ in "\(interval),2.01" }.joined(separator: ",") + "\n"
    }

    private func count(_ text: String) -> FrameLog.Count? {
        var log = FrameLog(URL(fileURLWithPath: "/nowhere"))
        return log.count(in: text)
    }

    private func rate(_ text: String) -> Double? { count(text).map { $0.frames / $0.seconds } }

    @Test func readsTheHUD() throws {
        #expect(count(hud("03:26:40.228", first: 65)) == nil, "the first line only says where counting starts")
        #expect(try #require(rate(hud("03:26:40.000", first: 65) + hud("03:26:41.000", first: 125) + hud("03:26:42.000", first: 185))) == 60)
        // At high rates a line lists only some of the frames it covers.
        #expect(try #require(rate(hud("03:26:40.000", first: 100, frames: 98, interval: 2.9) + hud("03:26:40.250", first: 220, frames: 98, interval: 2.9))) == 480)
        #expect(try #require(rate(hud("23:59:59.500", first: 65) + hud("00:00:00.500", first: 95))) == 30)
        // Another program's output can be on the same line.
        #expect(try #require(rate(hud("03:26:40.000", first: 65) + "loading le" + hud("03:26:41.000", first: 125))) == 60)
    }

    @Test func leavesOutPauses() throws {
        let loading = hud("03:26:50.000", first: 125, frames: 59).dropLast() + ",9000.00,0.10\n"
        let found = try #require(count(hud("03:26:40.000", first: 65) + loading))
        #expect(found == .init(frames: 60, seconds: 1, process: 96160))
    }

    @Test func readsWinesOwnLines() throws {
        func line(_ rate: String, _ chain: String = "0x7f979d8a1f60") -> String { "01d4:trace:fps:win32u_vkQueuePresentKHR \(chain) @ approx \(rate)fps, total 64.45fps\n" }
        #expect(count(line("0.00")) == nil, "Wine's first line comes before anything was counted")
        #expect(try #require(rate(line("0.00") + line("58.00") + line("62.00"))) == 60)
        #expect(try #require(rate("01bc:trace:fps:wined3d_cs_exec_present 00000000007F2790 @ approx 61.50fps\n")) == 61.5)
        // A launcher's window next to the game's.
        #expect(try #require(rate(line("10.00", "0x1") + line("60.00", "0x2") + line("60.00", "0x2"))) == 60)
    }

    @Test func followsAGrowingLog() throws {
        let file = try makeFile("log", in: temporaryFolder(), contents: Data(("header\n" + hud("03:26:40.000", first: 65)).utf8))
        var log = FrameLog(file), late = FrameLog(file, fromEnd: true)
        #expect(log.next() == nil && late.next() == nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        let line = Data(hud("03:26:41.000", first: 125).utf8)
        try handle.write(contentsOf: line.prefix(200))
        #expect(log.next() == nil, "half a line isn't read")
        try handle.write(contentsOf: line.dropFirst(200))
        #expect(log.next() == .init(frames: 60, seconds: 1, process: 96160))
        #expect(log.next() == nil)
        // One that joined later has nothing to compare the first line with.
        #expect(late.next() == nil)
        try handle.write(contentsOf: Data(hud("03:26:43.000", first: 185).utf8))
        #expect(late.next() == .init(frames: 60, seconds: 2, process: 96160))
    }

    @Test func keepsTheLogReadable() throws {
        let measured = (0..<400).map { hud("03:26:40.000", first: $0) + "01d4:trace:fps:x 0x1 @ approx 60.00fps\n" }.joined()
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

struct PerformanceRecordTests {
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
        record.add(PerformanceSample(seconds: 2, renderer: "D3DMetal"))
        record.add(PerformanceSample(seconds: 2))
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
        }

        @Test func leavesTheSteamClientOut() throws {
            let (steam, game) = try fake.addSteam()
            for id in [steam.id, game.id] { library.setMeasured(true, for: id) }
            #expect(library.session(for: steam.id)?.logsFrames == false && library.session(for: game.id)?.logsFrames == true)
        }
    }
}
