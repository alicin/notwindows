import Foundation

/// What a game used over a session.
struct PerformanceRecord: Codable, Hashable {
    /// A value followed over time.
    struct Figure: Codable, Hashable {
        private(set) var average = 0.0
        private(set) var highest = 0.0
        private(set) var seconds = 0.0

        mutating func add(_ value: Double, for seconds: Double) {
            guard seconds > 0 else { return }
            self.seconds += seconds
            average += (value - average) * seconds / self.seconds
            highest = max(highest, value)
        }
    }

    /// What one program drew.
    struct Drawing: Codable, Hashable {
        var renderer: String?
        var frameRate = Figure()
        var times = FrameTimes()

        var frames: Double { frameRate.average * frameRate.seconds }

        mutating func add(_ frames: FrameLog.Count) {
            let played = times.add(frames.times)
            let count = frames.frames + Double(played.count - frames.times.count)
            let seconds = frames.seconds + (played.reduce(0, +) - frames.times.reduce(0, +)) / 1000
            // Next to nothing is left of a sample from a loading screen.
            if count > 0, seconds > 0.25 { frameRate.add(count / seconds, for: seconds) }
        }
    }

    var start: Date
    /// What drew the game, to compare one with another.
    var renderer: String
    var seconds = 0.0
    /// Frames per second.
    var frameRate = Figure()
    /// The share of all the processor's cores, from 0 to 1.
    var processor = Figure()
    /// In bytes.
    var memory = Figure()
    /// In degrees Celsius.
    var processorTemperature = Figure()
    var graphicsTemperature = Figure()
    /// Whether macOS slowed the Mac down to cool it.
    var wasTooHot = false
    /// The frame rate during the slowest 1% of the frames. Nil when what draws the game only gives its rate.
    var slowestRate: Double?
    /// What each process drew, to tell the game from its launcher. Not needed once the session is over.
    var drawings: [Int32: Drawing]?
    /// What it was launched with that keeps the frame rate down.
    var frameLimit: Int?
    var isRetina: Bool?

    mutating func add(_ sample: PerformanceSample) {
        seconds += sample.seconds
        if let frames = sample.frames {
            // Without a process it's Wine that reports them. The renderer expected from the settings is the one then.
            var all = drawings ?? [0: Drawing(renderer: renderer)]
            all[frames.process ?? 0, default: Drawing()].add(frames)
            if let name = sample.renderer { all[frames.process ?? 0]?.renderer = name }
            drawings = all
            if let game = all.max(by: { ($0.value.frames, $0.key) < ($1.value.frames, $1.key) })?.value {
                frameRate = game.frameRate
                slowestRate = game.times.slowestRate
                if let name = game.renderer { renderer = name }
            }
        }
        if let value = sample.processor { processor.add(value, for: sample.seconds) }
        if let value = sample.memory { memory.add(value, for: sample.seconds) }
        if let value = sample.temperature.processor { processorTemperature.add(value, for: sample.seconds) }
        if let value = sample.temperature.graphics { graphicsTemperature.add(value, for: sample.seconds) }
        if sample.isTooHot { wasTooHot = true }
    }
}

/// What a game used since the sample before.
struct PerformanceSample: Equatable {
    var seconds = 0.0
    var frames: FrameLog.Count?
    var processor: Double?
    var memory: Double?
    var temperature = Thermometer.Reading()
    var isTooHot = false
    /// What drew the frames, if that can be told.
    var renderer: String?
}

/// The figures of a game that is running.
struct LivePerformance: Equatable {
    var record: PerformanceRecord
    /// The latest value of each.
    var frameRate: Double?
    var processor: Double?
    var memory: Double?
    var temperature = Thermometer.Reading()
    var isTooHot = false
    /// Whether the averages take this in, rather than wait for the player to return to the game.
    var isCounting = true
    /// Whether the game was started with its frame rate in the log, which can't be changed while it runs.
    var logsFrames: Bool
    private var sinceFrames = 0.0

    init(record: PerformanceRecord, logsFrames: Bool) {
        self.record = record
        self.logsFrames = logsFrames
    }

    mutating func add(_ sample: PerformanceSample, counts: Bool = true) {
        isCounting = counts
        if counts { record.add(sample) }
        processor = sample.processor ?? processor
        memory = sample.memory
        temperature = sample.temperature
        isTooHot = sample.isTooHot
        if let frames = sample.frames {
            frameRate = frames.frames / frames.seconds
            sinceFrames = 0
        } else {
            // The log doesn't have something for every sample.
            sinceFrames += sample.seconds
            if sinceFrames > 10 { frameRate = nil }
        }
    }
}

/// Follows one running game. Only the frame rate needs the game's help; the rest are figures macOS keeps anyway.
actor PerformanceMonitor {
    private let prefix: URL
    private let target: URL?
    private var log: FrameLog?
    private var processes: [Int32] = []
    private var lastLook = -TimeInterval.infinity
    private var lastSample = ProcessInfo.processInfo.systemUptime
    /// The processor time each program had used, and when it started, since macOS reuses their numbers.
    private var usage: [Int32: (start: UInt64, time: Double)] = [:]
    /// What each program that drew something draws with, or nil when that can't be told.
    private var renderers: [Int32: String?] = [:]

    init(prefix: URL, target: URL?, log: FrameLog?) {
        self.prefix = prefix
        self.target = target
        self.log = log
    }

    func sample() async -> PerformanceSample {
        if ProcessInfo.processInfo.systemUptime - lastLook > 10 || processes.isEmpty {
            processes = await WineProcesses.running(in: prefix, from: target).map(\.pid)
            lastLook = ProcessInfo.processInfo.systemUptime
        }
        let now = ProcessInfo.processInfo.systemUptime
        var sample = PerformanceSample(seconds: now - lastSample)
        lastSample = now

        var time = 0.0, memory = 0.0, current: [Int32: (start: UInt64, time: Double)] = [:]
        for process in processes {
            guard let info = Self.usage(of: process) else { continue }
            current[process] = (info.start, info.time)
            memory += info.memory
            if let before = usage[process], before.start == info.start { time += info.time - before.time }
        }
        if !usage.isEmpty, sample.seconds > 0 {
            sample.processor = min(time / sample.seconds / Double(ProcessInfo.processInfo.activeProcessorCount), 1)
        }
        if !current.isEmpty { sample.memory = memory }
        if current.count < processes.count { lastLook = -.infinity }
        usage = current

        sample.frames = log?.next()
        if let process = sample.frames?.process {
            if !renderers.keys.contains(process) { renderers[process] = Self.renderer(loadedAs: Self.files(loadedBy: process)) }
            sample.renderer = renderers[process] ?? nil
        }
        sample.temperature = await Thermometer.shared.read()
        sample.isTooHot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        return sample
    }

    /// A program's processor time in seconds and its memory in bytes, as Activity Monitor shows it.
    static func usage(of process: Int32) -> (start: UInt64, time: Double, memory: Double)? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process, RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { return nil }
        return (info.ri_proc_start_abstime, Double(info.ri_user_time + info.ri_system_time) * secondsPerTick, Double(info.ri_phys_footprint))
    }

    /// What draws a program, going by the files it has loaded. Programs often load a Direct3D they don't use, but DXVK
    /// and D9VK only load Wine's Vulkan once they're asked for something. Nil when it could be more than one.
    static func renderer(loadedAs files: Set<String>) -> String? {
        let usesVulkan = files.contains { $0.hasSuffix("/winevulkan.so") }
        let names = Set(files.compactMap { file -> String? in
            let parts = file.split(separator: "/")
            guard let library = parts.last, ["d3d9.dll", "d3d11.dll", "d3d12.dll"].contains(library) else { return nil }
            // .../renderer/<name>/wine/x86_64-windows/d3d11.dll, or .../lib/wine/x86_64-windows/d3d11.dll for Wine's own.
            switch parts.dropLast(3).last {
            case "d3dmetal": return "D3DMetal"
            case "dxmt": return "DXMT"
            case "dxvk", "dxvk3", "d9vk": return !usesVulkan ? nil : library == "d3d9.dll" ? "D9VK" : "DXVK"
            case "lib": return library == "d3d12.dll" ? nil : "WineD3D"
            default: return nil
            }
        })
        return names.count == 1 ? names.first : nil
    }

    /// The files a program has mapped into memory, its libraries among them. Takes some 20 ms.
    private static func files(loadedBy process: Int32) -> Set<String> {
        var files: Set<String> = []
        var address: UInt64 = 0
        var region = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        while proc_pidinfo(process, PROC_PIDREGIONPATHINFO, address, &region, size) == size {
            files.insert(withUnsafeBytes(of: &region.prp_vip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
            let next = region.prp_prinfo.pri_address + region.prp_prinfo.pri_size
            guard next > address else { break }
            address = next
        }
        return files
    }

    /// macOS counts processor time in ticks, which last 42 ns on Apple silicon.
    private static let secondsPerTick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) / 1e9
    }()
}
