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

    mutating func add(_ sample: PerformanceSample) {
        seconds += sample.seconds
        if let frames = sample.frames { frameRate.add(frames.frames / frames.seconds, for: frames.seconds) }
        if let value = sample.processor { processor.add(value, for: sample.seconds) }
        if let value = sample.memory { memory.add(value, for: sample.seconds) }
        if let value = sample.temperature.processor { processorTemperature.add(value, for: sample.seconds) }
        if let value = sample.temperature.graphics { graphicsTemperature.add(value, for: sample.seconds) }
        if sample.isTooHot { wasTooHot = true }
        if let name = sample.renderer { renderer = name }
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
    /// What draws the game, once that can be told.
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
    /// Whether the game was started with its frame rate in the log, which can't be changed while it runs.
    var logsFrames: Bool
    private var sinceFrames = 0.0

    init(record: PerformanceRecord, logsFrames: Bool) {
        self.record = record
        self.logsFrames = logsFrames
    }

    mutating func add(_ sample: PerformanceSample) {
        record.add(sample)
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
    /// The program that drew the latest frames.
    private var drawing: Int32?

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
        // A launcher can be drawing before the game is.
        if let process = sample.frames?.process, process != drawing {
            drawing = process
            sample.renderer = Self.renderer(loadedAs: Self.files(loadedBy: process))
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
