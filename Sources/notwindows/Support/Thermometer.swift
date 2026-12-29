import Foundation
import IOKit

/// How warm the processor and the graphics cores are, from the sensors of the Mac's system management controller.
///
/// Any app may read them, but Apple doesn't document which is which. See `sort`.
actor Thermometer {
    struct Reading: Equatable {
        var processor: Double?
        var graphics: Double?
    }

    static let shared = Thermometer()

    private var connection: io_connect_t = 0
    /// Found on the first reading, which takes a moment.
    private var sensors: (processor: [UInt32], graphics: [UInt32])?

    func read() -> Reading {
        if sensors == nil { sensors = findSensors() }
        return Reading(processor: average(sensors?.processor ?? []), graphics: average(sensors?.graphics ?? []))
    }

    private func average(_ sensors: [UInt32]) -> Double? {
        // Sensors of cores that are switched off read 0 or make no sense.
        let values = sensors.compactMap(temperature).filter { (10...130).contains($0) }
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    private func findSensors() -> (processor: [UInt32], graphics: [UInt32]) {
        #if arch(arm64)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return ([], []) }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS,
              let count = call(.value, key: Self.code("#KEY"), size: 4).map({ $0[48...51].reduce(0) { $0 << 8 | UInt32($1) } }) else { return ([], []) }
        let names = (0..<count).compactMap { index -> String? in
            guard let key = call(.keyAtIndex, index: index).map({ Self.word($0, at: 0) }), key >> 24 == UInt8(ascii: "T"),
                  let info = call(.keyInfo, key: key), Self.word(info, at: 28) == 4, Self.word(info, at: 32) == Self.code("flt ") else { return nil }
            return String(decoding: withUnsafeBytes(of: key.bigEndian, Array.init), as: UTF8.self)
        }
        let sorted = Self.sort(names)
        return (sorted.processor.map(Self.code), sorted.graphics.map(Self.code))
        #else
        return ([], [])
        #endif
    }

    /// Finds the sensors on Apple silicon's cores by their names. Those on the processor's start with Tp and Te, and
    /// those on the graphics cores with Tg. Only the M3 has its graphics cores and fast processor cores under Tf.
    static func sort(_ names: [String]) -> (processor: [String], graphics: [String]) {
        func those(_ prefixes: String...) -> [String] { names.filter { name in prefixes.contains { name.hasPrefix($0) } } }
        let graphics = those("Tg")
        return graphics.isEmpty ? (those("Tp", "Te", "Tf0", "Tf4"), those("Tf1", "Tf2")) : (those("Tp", "Te"), graphics)
    }

    private func temperature(_ sensor: UInt32) -> Double? {
        call(.value, key: sensor, size: 4).map { Double(Float(bitPattern: Self.word($0, at: 48))) }
    }

    // MARK: The controller's driver

    private enum Command: UInt8 { case value = 5, keyAtIndex = 8, keyInfo = 9 }

    /// Sends the driver its 80-byte block of parameters and returns the one it answers with: a sensor's name at 0, the
    /// size and type of its value at 28 and 32, the result at 40, the command at 42, an index at 44 and the value at 48.
    private func call(_ command: Command, key: UInt32 = 0, index: UInt32 = 0, size: UInt32 = 0) -> [UInt8]? {
        var input = [UInt8](repeating: 0, count: 80), output = input, length = output.count
        input.withUnsafeMutableBytes {
            $0.storeBytes(of: key, toByteOffset: 0, as: UInt32.self)
            $0.storeBytes(of: size, toByteOffset: 28, as: UInt32.self)
            $0.storeBytes(of: index, toByteOffset: 44, as: UInt32.self)
        }
        input[42] = command.rawValue
        guard IOConnectCallStructMethod(connection, 2, input, input.count, &output, &length) == KERN_SUCCESS, output[40] == 0 else { return nil }
        return output
    }

    private static func word(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }

    /// The number a four-letter name stands for.
    private static func code(_ name: String) -> UInt32 { name.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
}
